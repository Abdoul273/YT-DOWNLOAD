/// File de téléchargements : parallélisme, pause/reprise, relances, persistance.
/// Portage de nexus/taches.py.
///
/// Chaque téléchargement :
///   1. récupère les infos (cache de l'analyse si récent) ;
///   2. choisit les pistes (formats.planAudio) et résout les formats exacts ;
///   3. lance yt-dlp avec --load-info-json dans un dossier de travail privé
///      (les fichiers partiels y restent pour la reprise) ;
///   4. range le résultat dans Téléchargements/YT-NEXUS.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';

import 'analyse.dart' as analyse;
import 'erreurs.dart' as erreurs;
import 'formats.dart' as formats;
import 'langues.dart' as langues;
import 'miniatures.dart' as miniatures;
import 'natif.dart';
import 'persistance.dart';
import 'reglages.dart';

const enCours = {'analyse', 'telechargement', 'traitement', 'attente_relance'};
const actifs = {...enCours, 'en_attente', 'programme'};
const finis = {'termine', 'erreur', 'annule'};

const phasesPp = {
  'Merger': 'Fusion des pistes', 'FFmpegMerger': 'Fusion des pistes',
  'FFmpegExtractAudio': 'Conversion audio', 'ExtractAudio': 'Conversion audio',
  'EmbedSubtitle': 'Intégration des sous-titres', 'FFmpegEmbedSubtitle': 'Intégration des sous-titres',
  'EmbedThumbnail': 'Ajout de la miniature', 'FFmpegMetadata': 'Métadonnées', 'Metadata': 'Métadonnées',
  'SponsorBlock': 'Suppression des sponsors', 'ModifyChapters': 'Découpage des segments',
  'FFmpegSplitChapters': 'Découpage en chapitres', 'SplitChapters': 'Découpage en chapitres',
  'FFmpegVideoRemuxer': 'Conversion du conteneur', 'FFmpegSubtitlesConvertor': 'Conversion des sous-titres',
  'FFmpegThumbnailsConvertor': 'Conversion de la miniature', 'ThumbnailsConvertor': 'Conversion de la miniature',
  'CopyStream': 'Conversion pour TikTok / YouTube', 'FFmpegCopyStream': 'Conversion pour TikTok / YouTube',
};

double _maintenant() => DateTime.now().millisecondsSinceEpoch / 1000;

String _id() {
  final r = Random();
  return List.generate(12, (_) => r.nextInt(16).toRadixString(16)).join();
}

/// Élément à ajouter à la file.
class Ajout {
  final String url;
  final String? titre, miniature, chaine, groupe;
  final int? duree;
  const Ajout(this.url, {this.titre, this.miniature, this.chaine, this.duree, this.groupe});
}

/// Chapitre d'une vidéo (issu des métadonnées YouTube), stocké hors conteneur MP4
/// pour préserver la compatibilité TikTok/Reels tout en offrant une navigation riche.
class ChapitreVideo {
  final String titre;
  final int debutMs;
  final int finMs;

  const ChapitreVideo({required this.titre, required this.debutMs, required this.finMs});

  Duration get debut => Duration(milliseconds: debutMs);
  Duration get fin => Duration(milliseconds: finMs);
  Duration get duree => Duration(milliseconds: (finMs - debutMs).clamp(0, 1 << 31));

  Map<String, dynamic> versJson() => {'t': titre, 'd': debutMs, 'f': finMs};

  factory ChapitreVideo.depuisJson(Map m) => ChapitreVideo(
        titre: (m['t'] ?? '').toString().trim(),
        debutMs: ((m['d'] ?? 0) as num).round().clamp(0, 1 << 31),
        finMs: ((m['f'] ?? 0) as num).round().clamp(0, 1 << 31),
      );
}

/// Extrait la liste normalisée des chapitres depuis un JSON `yt-dlp`.
List<ChapitreVideo> extraireChapitresInfo(Map info) {
  final bruts = info['chapters'];
  if (bruts is! List || bruts.isEmpty) return const [];
  final dureeTotaleMs = (((info['duration'] as num?) ?? 0) * 1000).round();
  final intermediaires = <({String titre, int debutMs, int finMs})>[];
  for (final e in bruts) {
    if (e is! Map) continue;
    final debSec = e['start_time'];
    if (debSec is! num) continue;
    final debMs = (debSec * 1000).round().clamp(0, 1 << 31);
    final finSec = e['end_time'];
    final finMs = finSec is num ? (finSec * 1000).round().clamp(debMs, 1 << 31) : debMs;
    final titre = (e['title'] ?? '').toString().trim();
    intermediaires.add((
      titre: titre.isEmpty ? 'Chapitre ${intermediaires.length + 1}' : titre,
      debutMs: debMs,
      finMs: finMs,
    ));
  }
  if (intermediaires.isEmpty) return const [];
  intermediaires.sort((a, b) => a.debutMs.compareTo(b.debutMs));
  final resultat = <ChapitreVideo>[];
  for (var i = 0; i < intermediaires.length; i++) {
    final c = intermediaires[i];
    final suivantDeb = i + 1 < intermediaires.length ? intermediaires[i + 1].debutMs : dureeTotaleMs;
    final finEffectif = c.finMs > c.debutMs ? c.finMs : (suivantDeb > c.debutMs ? suivantDeb : c.debutMs);
    resultat.add(ChapitreVideo(titre: c.titre, debutMs: c.debutMs, finMs: finEffectif));
  }
  return resultat;
}

class Tache {
  String id, url, titre, statut, phase = '', message = '', erreur = '', pistes = '';
  String? miniature, chaine, groupe;
  int? duree, eta;
  Map<String, dynamic> options;
  double progression = 0, vitesse = 0, cree, tentatives = 0;
  double? fin, programme;
  int telecharge = 0, total = 0, tailleFichier = 0;
  int priorite = 0;
  List<FichierPublie> fichiers = [];
  List<ChapitreVideo> chapitres = [];

  // interne
  String? arret; // "pause" | "annule" | "reattendre" (Wi-Fi perdu)
  Completer<void>? _reveil;
  List<(String, int, String)> parties = []; // (format_id, taille, libellé)

  Tache(this.url, this.options, {String? titre, this.miniature, this.chaine, this.duree, this.groupe})
      : id = _id(),
        titre = titre ?? url,
        statut = options['programme'] != null ? 'programme' : 'en_attente',
        programme = (options['programme'] as num?)?.toDouble(),
        cree = _maintenant();

  String get dossierTravail => '${Natif.dossierTravail}/$id';
  FichierPublie? get fichierPrincipal {
    if (fichiers.isEmpty) return null;
    final medias = fichiers.where((f) => f.mime.startsWith('video') || f.mime.startsWith('audio'));
    return medias.isNotEmpty ? medias.reduce((a, b) => a.taille >= b.taille ? a : b) : fichiers.first;
  }

  Map<String, dynamic> versJson() => {
        'id': id, 'url': url, 'titre': titre, 'miniature': miniature, 'chaine': chaine, 'duree': duree,
        'groupe': groupe, 'options': options, 'statut': statut, 'progression': progression,
        'telecharge': telecharge, 'total': total, 'message': message, 'erreur': erreur,
        'fichiers': [for (final f in fichiers) f.versJson()],
        if (chapitres.isNotEmpty) 'chapitres': [for (final c in chapitres) c.versJson()],
        'taille_fichier': tailleFichier, 'pistes': pistes,
        'cree': cree, 'fin': fin, 'programme': programme, 'tentatives': tentatives, 'phase': phase, 'priorite': priorite,
      };

  factory Tache.depuis(Map d) {
    final t = Tache(d['url'], ((d['options'] as Map?) ?? {}).cast<String, dynamic>());
    t
      ..id = d['id'] ?? t.id
      ..titre = d['titre'] ?? t.url
      ..miniature = d['miniature']
      ..chaine = d['chaine']
      ..duree = (d['duree'] as num?)?.toInt()
      ..groupe = d['groupe']
      ..statut = d['statut'] ?? 'en_attente'
      ..progression = ((d['progression'] ?? 0) as num).toDouble()
      ..telecharge = ((d['telecharge'] ?? 0) as num).toInt()
      ..total = ((d['total'] ?? 0) as num).toInt()
      ..message = d['message'] ?? ''
      ..erreur = d['erreur'] ?? ''
      ..fichiers = [for (final f in (d['fichiers'] as List?) ?? []) FichierPublie.depuis(f as Map)]
      ..chapitres = [
        for (final c in (d['chapitres'] as List?) ?? [])
          if (c is Map) ChapitreVideo.depuisJson(c),
      ]
      ..tailleFichier = ((d['taille_fichier'] ?? 0) as num).toInt()
      ..pistes = d['pistes'] ?? ''
      ..cree = ((d['cree'] ?? 0) as num).toDouble()
      ..fin = (d['fin'] as num?)?.toDouble()
      ..programme = (d['programme'] as num?)?.toDouble()
      ..tentatives = ((d['tentatives'] ?? 0) as num).toDouble()
      ..phase = d['phase'] ?? '';
    t.priorite = (d['priorite'] as num?)?.toInt() ?? 0;
    return t;
  }
}

class Gestionnaire extends ChangeNotifier {
  final taches = <Tache>[];
  Timer? _minuteur, _sauvegarde;
  StreamSubscription<String>? _commandesNotif;
  double _derniereNotif = 0, _dernierReseau = 0;
  String _reseau = 'inconnu';
  bool _serviceActif = false;
  bool _ecriture = false, _aRecrire = false;
  bool _detruit = false;
  Completer<void>? _finEcriture;
  final _reservationsEspace = <String, int>{};
  String? avertissement;

  /// Nombre de téléchargements actifs et débit total : écoutés par l'en-tête et la barre
  /// de navigation, qui ne se reconstruisent ainsi que si la valeur change vraiment.
  final nbActifsN = ValueNotifier<int>(0);
  final debitN = ValueNotifier<double>(0);

  /// Incrémenté à chaque changement autre que l'avancement d'un téléchargement
  /// (ajout, fin, suppression…) : la bibliothèque n'a pas à se reconstruire 4 fois par seconde.
  final statuts = ValueNotifier<int>(0);

  File get _fichier => File('${Natif.dossierFichiers}/taches.json');

  Iterable<Tache> get enCoursListe => taches.where((t) => actifs.contains(t.statut) || t.statut == 'pause');
  int get nbActifs => taches.where((t) => actifs.contains(t.statut)).length;
  double get debit => taches.where((t) => t.statut == 'telechargement').fold(0.0, (a, t) => a + t.vitesse);

  List<Tache> get fileAttente {
    final liste = taches.reversed.where((t) => const {'en_attente', 'pause', 'programme'}.contains(t.statut)).toList();
    final rangs = {for (var i = 0; i < liste.length; i++) liste[i].id: i};
    liste.sort((a, b) {
      final p = b.priorite.compareTo(a.priorite);
      return p != 0 ? p : rangs[a.id]!.compareTo(rangs[b.id]!);
    });
    return liste;
  }

  /// Position dans la file d'attente ; aucun téléchargement actif n'est interrompu.
  void deplacer(String id, int position) {
    final liste = fileAttente;
    final ancien = liste.indexWhere((t) => t.id == id);
    if (ancien < 0) return;
    final cible = position.clamp(0, liste.length - 1);
    if (ancien == cible) return;
    liste.insert(cible, liste.removeAt(ancien));
    for (var i = 0; i < liste.length; i++) {
      liste[i].priorite = liste.length - i;
    }
    _touche(sauver: true);
  }

  Future<void> demarrer() async {
    _commandesNotif ??= Natif.actionsTelechargement.listen((action) {
      if (action == 'pause_tout') actionGlobale(action);
    });
    final lecture = await lireJsonSecours(_fichier, _decoderTaches);
    avertissement = lecture.avertissement;
    if (lecture.donnees != null) {
      for (final t in lecture.donnees!) {
        if (enCours.contains(t.statut)) {
          // Interrompu par la fermeture de l'app : on reprend automatiquement.
          t
            ..statut = 'en_attente'
            ..phase = ''
            ..message = 'Reprise après redémarrage';
        }
        taches.add(t);
      }
    }
    _minuteur = Timer.periodic(const Duration(milliseconds: 700), (_) => _repartir());
    if (lecture.donnees != null || lecture.avertissement == null) {
      unawaited(_verifierFichiers());
      unawaited(_garderMiniatures());
    }
  }

  /// Miniatures des tâches gardées sur le disque (visibles hors ligne), les autres supprimées.
  Future<void> _garderMiniatures() async {
    await miniatures.nettoyer(taches.map((t) => t.miniature));
    for (final t in taches.toList()) {
      await miniatures.garder(t.miniature);
    }
  }

  /// Signale les fichiers supprimés depuis une autre app.
  Future<void> _verifierFichiers() async {
    for (final t in taches.where((t) => t.statut == 'termine' && t.fichiers.isNotEmpty).toList()) {
      final p = t.fichierPrincipal;
      if (p != null && !await Natif.existe(p.uri)) t.message = 'Fichier déplacé ou supprimé';
    }
    _touche();
  }

  @override
  void dispose() {
    _detruit = true;
    _minuteur?.cancel();
    _sauvegarde?.cancel();
    _commandesNotif?.cancel();
    super.dispose();
  }

  // ── état ────────────────────────────────────────────────────────────
  void _touche({bool sauver = false, bool progres = false}) {
    if (_detruit) return;
    if (!progres) statuts.value++;
    nbActifsN.value = nbActifs;
    debitN.value = debit;
    notifyListeners();
    _majService();
    if (sauver) {
      _sauver();
    } else {
      _sauvegarde ??= Timer(const Duration(seconds: 5), _sauver);
    }
  }

  /// Écritures l'une après l'autre : deux écritures simultanées dans le même fichier
  /// temporaire pouvaient produire un JSON tronqué et faire perdre toute la liste.
  Future<void> sauvegarder() => _sauver();

  /// Enregistre les chapitres découverts à la volée pour une vidéo déjà téléchargée.
  void mettreAJourChapitres(Tache t, List<ChapitreVideo> liste) {
    if (liste.isEmpty) return;
    t.chapitres = liste;
    _touche();
  }

  /// Renomme le titre d'un média téléchargé et met à jour son nom de fichier dans MediaStore.
  Future<bool> renommer(String id, String nouveauTitre) async {
    final t = _get(id);
    final propre = nouveauTitre.trim();
    if (t == null || propre.isEmpty) return false;
    final f = t.fichierPrincipal;
    if (f != null && f.uri.isNotEmpty) {
      final maj = await Natif.renommerFichier(f.uri, propre);
      if (maj != null) {
        final idx = t.fichiers.indexOf(f);
        if (idx >= 0) {
          t.fichiers[idx] = FichierPublie(
            maj.nom.isNotEmpty ? maj.nom : f.nom,
            f.uri,
            maj.chemin.isNotEmpty ? maj.chemin : f.chemin,
            f.mime,
            f.taille,
          );
        }
      }
    }
    t.titre = propre;
    _touche(sauver: true);
    return true;
  }

  /// Extrait la piste audio d'une vidéo déjà téléchargée (MP3 ou M4A) et l'ajoute à la médiathèque.
  Future<Tache> extraireAudio(Tache source, {String format = 'mp3'}) async {
    final f = source.fichierPrincipal;
    if (f == null || f.uri.isEmpty) {
      throw StateError('Aucun fichier vidéo source disponible.');
    }
    final audio = await Natif.extraireAudio(uri: f.uri, titre: source.titre, format: format);
    final cree = Tache(
      source.url,
      {...source.options, 'type': 'audio', 'format_audio': format, 'audio_format': format, 'extrait_de': source.id},
      titre: source.titre,
      miniature: source.miniature,
      chaine: source.chaine,
      duree: source.duree,
      groupe: source.groupe,
    )
      ..statut = 'termine'
      ..progression = 100
      ..fichiers = [audio]
      ..tailleFichier = audio.taille
      ..fin = _maintenant()
      ..chapitres = List.of(source.chapitres);
    taches.insert(0, cree);
    _touche(sauver: true);
    return cree;
  }

  /// Enregistre un fichier orphelin trouvé dans Téléchargements/YT-NEXUS dans la médiathèque.
  Tache importerFichierOrphelin(FichierPublie f) {
    for (final t in taches) {
      if (t.fichiers.any((x) => f.uri.isNotEmpty && x.uri == f.uri)) return t;
    }
    final estAudio = f.mime.startsWith('audio') ||
        RegExp(r'\.(mp3|m4a|opus|ogg|aac|flac|wav)$', caseSensitive: false).hasMatch(f.nom);
    final sansExt = f.nom.replaceFirst(RegExp(r'\.[a-zA-Z0-9]{2,5}$'), '').trim();
    final t = Tache(
      f.uri,
      {'type': estAudio ? 'audio' : 'video', 'importe': true},
      titre: sansExt.isEmpty ? f.nom : sansExt,
    )
      ..statut = 'termine'
      ..progression = 100
      ..fichiers = [f]
      ..tailleFichier = f.taille
      ..fin = _maintenant();
    taches.insert(0, t);
    _touche(sauver: true);
    return t;
  }

  /// Supprime les entrées marquées terminées dont le fichier n'existe plus sur l'appareil.
  Future<int> nettoyerReferencesManquantes() async {
    final obsoletes = <Tache>[];
    for (final t in List.of(taches)) {
      if (t.statut != 'termine') continue;
      final f = t.fichierPrincipal;
      if (f == null || f.uri.isEmpty || !await Natif.existe(f.uri)) {
        obsoletes.add(t);
      }
    }
    if (obsoletes.isEmpty) return 0;
    for (final t in obsoletes) {
      taches.remove(t);
      PlaylistsLocales.retirerPartout(t.id);
    }
    _touche(sauver: true);
    return obsoletes.length;
  }

  Future<void> _sauver() async {
    _sauvegarde?.cancel();
    _sauvegarde = null;
    if (_ecriture) {
      _aRecrire = true;
      return _finEcriture!.future;
    }
    _ecriture = true;
    final fin = _finEcriture = Completer<void>();
    try {
      do {
        _aRecrire = false;
        try {
          await ecrireJsonSecours(_fichier, [for (final t in taches) t.versJson()], _decoderTaches);
        } catch (e) {
          avertissement = 'Impossible de sauvegarder l’historique : $e';
          if (!_detruit) notifyListeners();
        }
      } while (_aRecrire);
    } finally {
      _ecriture = false;
      fin.complete();
    }
  }

  /// Notification de premier plan : garde l'app en vie pendant les téléchargements.
  void _majService() {
    final actives = taches.where((t) => actifs.contains(t.statut)).toList();
    if (actives.isEmpty) {
      if (_serviceActif) {
        _serviceActif = false;
        _derniereNotif = 0;
        Natif.service(false);
      }
      return;
    }
    _serviceActif = true;
    final m = _maintenant();
    if (m - _derniereNotif < 1) return;
    _derniereNotif = m;
    final dl = actives.where((t) => enCours.contains(t.statut)).toList();
    final premier = dl.isNotEmpty ? dl.first : actives.first;
    final prog = premier.statut != 'telechargement' ? -1 : premier.progression.round().clamp(0, 100);
    final titre = premier.titre;
    final texte = [
      premier.phase.isNotEmpty ? premier.phase : dl.isEmpty ? 'En attente' : 'Préparation',
      if (prog >= 0) '$prog %',
      if (premier.total > 0) '${formaterTaille(premier.telecharge)} / ${formaterTaille(premier.total)}',
      if (premier.vitesse > 0) '${formaterTaille(premier.vitesse)}/s',
      if (premier.eta != null && premier.vitesse > 0) 'reste ${formaterDuree(premier.eta)}',
      if (actives.length > 1) '${actives.length} téléchargements dans la file',
    ].join(' · ');
    Natif.service(true, titre: titre, texte: texte, progression: prog, lignes: [
      for (final t in actives.take(6))
        '${t.statut == 'telechargement' ? '${t.progression.round()} %' : t.phase.isNotEmpty ? t.phase : t.statut == 'programme' ? 'Programmé' : 'En attente'} · ${t.titre}',
      if (actives.length > 6) 'Et ${actives.length - 6} autres téléchargements',
    ]);
  }

  void _maj(Tache t, {bool sauver = false}) => _touche(sauver: sauver);

  // ── actions ─────────────────────────────────────────────────────────
  /// Les variantes de liens YouTube désignent la même vidéo (sans les paramètres de partage).
  static String cleVideo(String url) {
    final u = Uri.tryParse(analyse.normaliserUrl(url));
    if (u == null) return url.trim();
    final h = u.host.toLowerCase().replaceFirst(RegExp(r'^(www\.|m\.|music\.)'), '');
    String? id;
    if (h == 'youtu.be' && u.pathSegments.isNotEmpty) id = u.pathSegments.first;
    if (h == 'youtube.com' || h == 'youtube-nocookie.com') {
      id = u.queryParameters['v'];
      if (id == null && u.pathSegments.length >= 2 && const ['shorts', 'embed', 'live'].contains(u.pathSegments.first)) {
        id = u.pathSegments[1];
      }
    }
    return id != null && id.isNotEmpty ? 'youtube:$id' : u.replace(fragment: '').toString();
  }

  /// Un audio et une vidéo du même lien restent deux téléchargements différents.
  Future<Tache?> doublon(String url, String type) async {
    final cle = cleVideo(url);
    final candidates = taches.where((t) => cleVideo(t.url) == cle && (t.options['type'] ?? 'video') == type).toList();
    for (final t in candidates) {
      if (actifs.contains(t.statut) || t.statut == 'pause') return t;
      if (t.statut == 'termine' && t.fichierPrincipal != null && await Natif.existe(t.fichierPrincipal!.uri)) return t;
    }
    return null;
  }

  Future<List<Tache>> ajouter(List<Ajout> elements, Map<String, dynamic> options, {bool retelcharger = false}) async {
    // Les options non précisées prennent les réglages actuels
    options = {
      for (final k in const ['type', 'qualite', 'conteneur', 'format_audio', 'qualite_audio', 'langue_audio', 'garder_vo', 'sponsorblock', 'compatible'])
        k: reglages[k],
      ...options,
    };
    final nouvelles = <Tache>[];
    final vues = <String>{};
    for (final e in elements) {
      if (e.url.isEmpty || !vues.add(cleVideo(e.url))) continue;
      final existante = await doublon(e.url, options['type'] as String);
      if (existante != null && (!retelcharger || existante.statut != 'termine')) continue;
      // Une autre demande a pu ajouter ce lien pendant la vérification Android.
      if (taches.any((t) => cleVideo(t.url) == cleVideo(e.url) && t.options['type'] == options['type'] &&
          (actifs.contains(t.statut) || t.statut == 'pause'))) {
        continue;
      }
      final t = Tache(e.url, Map.of(options),
          titre: e.titre, miniature: e.miniature, chaine: e.chaine, duree: e.duree, groupe: e.groupe);
      taches.insert(0, t);
      nouvelles.add(t);
    }
    if (nouvelles.isNotEmpty) {
      _touche(sauver: true);
      _repartir();
    }
    return nouvelles;
  }

  Tache? _get(String id) => taches.where((t) => t.id == id).firstOrNull;

  void _reveiller(Tache t) {
    if (t._reveil != null && !t._reveil!.isCompleted) t._reveil!.complete();
  }

  void pause(String id) {
    final t = _get(id);
    if (t == null) return;
    if (enCours.contains(t.statut)) {
      t.arret = 'pause';
      _reveiller(t);
      Natif.arreter(t.id);
    } else if (t.statut == 'en_attente' || t.statut == 'programme') {
      t
        ..statut = 'pause'
        ..phase = '';
      _maj(t, sauver: true);
    }
  }

  void reprendre(String id) {
    final t = _get(id);
    if (t == null || !{'pause', 'erreur', 'annule'}.contains(t.statut)) return;
    if (t.statut != 'pause') {
      t
        ..tentatives = 0
        ..progression = 0;
    }
    t
      ..statut = 'en_attente'
      ..erreur = ''
      ..message = ''
      ..phase = '';
    _maj(t, sauver: true);
  }

  void relancer(String id) {
    final t = _get(id);
    if (t == null || enCours.contains(t.statut)) return;
    analyse.oublier(t.url);
    t
      ..tentatives = 0
      ..statut = 'en_attente'
      ..erreur = ''
      ..message = ''
      ..phase = ''
      ..progression = 0
      ..fichiers = []
      ..telecharge = 0;
    _maj(t, sauver: true);
  }

  void changerQualite(String id, String qualite) {
    final t = _get(id);
    if (t == null || !const {'erreur', 'annule'}.contains(t.statut)) return;
    t.options[t.options['type'] == 'audio' ? 'format_audio' : 'qualite'] = qualite;
    analyse.oublier(t.url);
    relancer(id);
  }

  void annuler(String id) {
    final t = _get(id);
    if (t == null) return;
    if (enCours.contains(t.statut)) {
      t.arret = 'annule';
      _reveiller(t);
      Natif.arreter(t.id);
    } else if ({'en_attente', 'programme', 'pause'}.contains(t.statut)) {
      _menage(t);
      t
        ..statut = 'annule'
        ..phase = ''
        ..vitesse = 0
        ..eta = null;
      _maj(t, sauver: true);
    }
  }

  Future<void> supprimer(String id, {bool fichier = false}) async {
    final t = _get(id);
    if (t == null) return;
    if (enCours.contains(t.statut)) {
      t.arret = 'annule';
      _reveiller(t);
      await Natif.arreter(t.id);
    } else if (t.statut != 'termine') {
      _menage(t);
    }
    if (fichier) {
      for (final f in t.fichiers) {
        try {
          await Natif.supprimerFichier(f.uri);
        } catch (_) {}
      }
    }
    taches.remove(t);
    PlaylistsLocales.retirerPartout(t.id);
    _touche(sauver: true);
  }

  void actionGlobale(String action) {
    for (final t in taches.toList()) {
      switch (action) {
        case 'pause_tout' when actifs.contains(t.statut):
          pause(t.id);
        case 'reprendre_tout' when t.statut == 'pause':
          reprendre(t.id);
        case 'relancer_erreurs' when t.statut == 'erreur':
          relancer(t.id);
        case 'vider_termines' when t.statut == 'termine':
          supprimer(t.id);
        case 'vider_echecs' when t.statut == 'erreur' || t.statut == 'annule':
          supprimer(t.id);
      }
    }
  }

  /// Dossiers de travail qui ne servent plus (hors téléchargements actifs ou en pause).
  List<Directory> _orphelins() {
    final garder = {for (final t in taches) if (actifs.contains(t.statut) || t.statut == 'pause') t.id};
    try {
      return Directory(Natif.dossierTravail)
          .listSync()
          .whereType<Directory>()
          .where((d) => !garder.contains(d.uri.pathSegments.where((s) => s.isNotEmpty).last))
          .toList();
    } catch (_) {
      return [];
    }
  }

  static int _tailleDossier(Directory d) {
    var n = 0;
    try {
      for (final f in d.listSync(recursive: true).whereType<File>()) {
        n += f.lengthSync();
      }
    } catch (_) {}
    return n;
  }

  /// Octets occupés par les fichiers temporaires (partiels, caches d'analyse).
  int tailleTemporaires() {
    var n = _orphelins().fold(0, (a, d) => a + _tailleDossier(d));
    final infos = Directory('${Natif.dossierCache}/infos');
    if (infos.existsSync()) n += _tailleDossier(infos);
    return n;
  }

  /// Comme [tailleTemporaires], sans bloquer l'interface (parcours dans un autre isolate).
  Future<int> tailleTemporairesAsync() {
    final garder = {for (final t in taches) if (actifs.contains(t.statut) || t.statut == 'pause') t.id};
    final travail = Natif.dossierTravail, infos = '${Natif.dossierCache}/infos';
    return compute(_tailleTemporairesIsolat, (travail, infos, garder));
  }

  /// Supprime les temporaires ; renvoie les octets libérés.
  int viderTemporaires() {
    final n = tailleTemporaires();
    for (final d in _orphelins()) {
      try {
        d.deleteSync(recursive: true);
      } catch (_) {}
    }
    final infos = Directory('${Natif.dossierCache}/infos');
    try {
      if (infos.existsSync()) {
        final garder = {for (final t in taches) if (actifs.contains(t.statut) || t.statut == 'pause') '${t.id}.json'};
        for (final f in infos.listSync().whereType<File>()) {
          if (!garder.contains(f.uri.pathSegments.last)) f.deleteSync();
        }
      }
    } catch (_) {}
    return n;
  }

  /// Rapport pour comprendre les échecs (à copier/coller).
  String rapport() {
    final b = StringBuffer('YT-NEXUS ${Natif.versionApp} · yt-dlp ${Natif.version}\n')
      ..writeln('Android · réseau : $_reseau · Wi-Fi seul : ${reglages['wifi_seulement']} · éco données : ${reglages['eco_donnees']}')
      ..writeln('Tâches : ${taches.length} (erreurs : ${taches.where((t) => t.statut == 'erreur').length})');
    for (final t in taches.where((t) => t.statut == 'erreur').take(10)) {
      b
        ..writeln('\n— ${t.titre}')
        ..writeln('  ${t.url}')
        ..writeln('  options : ${jsonEncode(t.options)}')
        ..writeln('  erreur : ${t.erreur.split('\n').take(6).join(' | ')}');
    }
    return b.toString();
  }

  /// Supprime les fichiers partiels d'un téléchargement abandonné.
  void _menage(Tache t) {
    try {
      final d = Directory(t.dossierTravail);
      if (d.existsSync()) d.deleteSync(recursive: true);
    } catch (_) {}
    try {
      File('${Natif.dossierCache}/infos/${t.id}.json').deleteSync();
    } catch (_) {}
  }

  // ── exécution ───────────────────────────────────────────────────────
  /// Dans la plage horaire choisie (ex. 23:00 → 07:00, qui peut passer minuit) ?
  bool _dansLaPlage() {
    if (reglages['plage_active'] != true) return true;
    final d = (reglages['plage_debut'] as num).toInt(), f = (reglages['plage_fin'] as num).toInt();
    final n = DateTime.now();
    final h = n.hour * 60 + n.minute;
    if (d == f) return true;
    return d < f ? h >= d && h < f : h >= d || h < f;
  }

  static String heure(int minutes) =>
      '${(minutes ~/ 60).toString().padLeft(2, '0')}:${(minutes % 60).toString().padLeft(2, '0')}';

  /// Raison pour laquelle aucun téléchargement ne doit tourner maintenant (null = libre).
  String? get raisonAttente {
    if (reglages['wifi_seulement'] == true && (_reseau == 'mobile' || _reseau == 'inconnu')) return 'En attente du Wi-Fi';
    if (!_dansLaPlage()) {
      return 'En attente de la plage ${heure((reglages['plage_debut'] as num).toInt())}–${heure((reglages['plage_fin'] as num).toInt())}';
    }
    return null;
  }

  void _repartir() {
    final max = (reglages['simultanes'] as num).toInt();
    var actives = taches.where((t) => enCours.contains(t.statut)).length;
    final m = _maintenant();
    var change = false;
    if (reglages['wifi_seulement'] != true) {
      _reseau = 'inconnu';
      _dernierReseau = 0;
    } else if (m - _dernierReseau >= 4) {
      _dernierReseau = m;
      Natif.reseau().then((r) => _reseau = r).catchError((_) => _reseau = 'autre');
    }
    final raison = raisonAttente;
    if (raison != null && reglages['wifi_seulement'] == true && _reseau == 'mobile') {
      // Wi-Fi perdu en cours de route : on met en attente (les fichiers partiels sont gardés)
      for (final t in taches.where((t) => enCours.contains(t.statut) && t.arret == null)) {
        t.arret = 'reattendre';
        _reveiller(t);
        Natif.arreter(t.id);
      }
    }
    for (final t in taches.where((t) => t.statut == 'en_attente')) {
      final voulue = raison ?? '';
      if (t.phase != voulue && (voulue.isNotEmpty || t.phase.startsWith('En attente de'))) {
        t.phase = voulue;
        change = true;
      }
    }
    for (final t in taches) {
      if (t.statut == 'programme' && (t.programme ?? 0) <= m) {
        t.statut = 'en_attente';
        change = true;
      }
    }
    // La priorité choisie est conservée ; par défaut, les plus anciennes passent d'abord.
    for (final t in fileAttente) {
      if (actives >= max || raison != null) break;
      if (t.statut == 'en_attente') {
        t
          ..statut = 'analyse'
          ..arret = null;
        actives++;
        change = true;
        unawaited(_executer(t));
      }
    }
    if (change) _touche();
  }

  Future<void> _executer(Tache t) async {
    try {
      await _executerAvecRelances(t);
    } catch (e) {
      t
        ..statut = 'erreur'
        ..erreur = 'Erreur interne : $e'
        ..vitesse = 0
        ..eta = null;
      _maj(t, sauver: true);
    } finally {
      _reservationsEspace.remove(t.id);
    }
  }

  Future<void> _executerAvecRelances(Tache t) async {
    final relances = (reglages['relances'] as num).toInt();
    var clientSecours = false;
    var secoursTente = false;
    while (true) {
      var (ok, message, passagere) = (false, '', false);
      if (t.arret == null) {
        t.tentatives++;
        (ok, message, passagere) = await _uneTentative(t, clientSecours: clientSecours);
      }
      if (t.arret == 'pause') {
        t
          ..statut = 'pause'
          ..phase = ''
          ..vitesse = 0
          ..eta = null;
        return _maj(t, sauver: true);
      }
      if (t.arret == 'reattendre') {
        t
          ..statut = 'en_attente'
          ..arret = null
          ..phase = ''
          ..vitesse = 0
          ..eta = null;
        return _maj(t, sauver: true);
      }
      if (t.arret == 'annule') {
        _menage(t);
        t
          ..statut = 'annule'
          ..phase = ''
          ..vitesse = 0
          ..eta = null;
        return _maj(t, sauver: true);
      }
      if (ok) return _terminer(t);
      final bloqueeOu403 = message.contains('403') || erreurs.remede(message) == erreurs.Remede.cookies;
      if (!secoursTente && bloqueeOu403 && t.tentatives <= relances + 1) {
        clientSecours = true;
        secoursTente = true;
        analyse.oublier(t.url);
        t
          ..statut = 'attente_relance'
          ..vitesse = 0
          ..eta = null
          ..phase = 'Bascule sur un client de secours…'
          ..message = '';
        _maj(t);
        t._reveil = Completer();
        await Future.any([t._reveil!.future, Future.delayed(const Duration(seconds: 1))]);
        continue;
      }
      if (passagere && t.tentatives <= relances) {
        // Alterner Innertube (visitorData frais) et client de secours en cas de 403/blocage répété.
        if (bloqueeOu403) clientSecours = !clientSecours;
        final attente = min(60, 5 * pow(2, t.tentatives - 1).toInt());
        t
          ..statut = 'attente_relance'
          ..vitesse = 0
          ..eta = null
          ..phase = 'Nouvelle tentative dans $attente s (${t.tentatives.toInt()}/$relances)'
          ..message = message;
        _maj(t);
        analyse.oublier(t.url); // liens peut-être expirés (403)
        t._reveil = Completer();
        await Future.any([t._reveil!.future, Future.delayed(Duration(seconds: attente))]);
        continue;
      }
      t
        ..statut = 'erreur'
        ..erreur = message
        ..phase = ''
        ..vitesse = 0
        ..eta = null;
      return _maj(t, sauver: true);
    }
  }

  Future<void> _terminer(Tache t) async {
    t
      ..statut = 'traitement'
      ..phase = 'Enregistrement dans Téléchargements…';
    _maj(t);
    String sous = '';
    if (t.groupe != null && reglages['sous_dossier_playlist'] == true) {
      sous = t.groupe!.replaceAll(RegExp(r'[\\/:*?"<>|]+'), '_').trim();
      if (sous.length > 120) sous = sous.substring(0, 120);
    }
    try {
      t.fichiers = await Natif.publier(t.dossierTravail, sous);
    } catch (e) {
      t
        ..statut = 'erreur'
        ..erreur = "Impossible d'enregistrer le fichier : $e"
        ..phase = '';
      return _maj(t, sauver: true);
    }
    t
      ..statut = 'termine'
      ..progression = 100
      ..phase = ''
      ..vitesse = 0
      ..eta = null
      ..tailleFichier = t.fichiers.fold(0, (a, f) => a + f.taille)
      ..fin = _maintenant()
      ..erreur = ''
      ..message = '';
    _maj(t, sauver: true);
    unawaited(miniatures.garder(t.miniature));
    try {
      File('${Natif.dossierCache}/infos/${t.id}.json').deleteSync();
    } catch (_) {}
    if (reglages['notifications'] == true) Natif.notifier('Téléchargement terminé', t.titre);
  }

  /// (réussi, message d'erreur, erreur passagère ?)
  Future<(bool, String, bool)> _uneTentative(Tache t, {bool clientSecours = false}) async {
    var o = t.options;
    t
      ..statut = 'analyse'
      ..phase = 'Analyse de la vidéo'
      ..erreur = '';
    _maj(t);
    final Map<String, dynamic> info;
    try {
      info = await analyse.infoComplete(
        t.url,
        frais: t.tentatives > 1 || clientSecours,
        clientSecours: clientSecours,
      );
    } on analyse.ErreurAnalyse catch (e) {
      return (false, e.message, e.passagere);
    }
    if (t.arret != null) return (false, '', false);
    if (info['live_status'] == 'is_live') {
      return (false, "Les directs en cours ne sont pas pris en charge : attends la fin du live.", false);
    }

    // Économie de données : qualité plafonnée tant qu'on est sur le réseau mobile
    if (reglages['eco_donnees'] == true && o['type'] != 'audio') {
      final plafond = int.tryParse('${reglages['eco_qualite']}') ?? 480;
      final voulue = int.tryParse('${o['qualite'] ?? reglages['qualite']}');
      var mobile = false;
      try {
        mobile = await Natif.reseau() == 'mobile';
      } catch (_) {}
      if (mobile && (voulue == null || voulue > plafond)) {
        o = {...o, 'qualite': '$plafond'};
        t.message = 'Données mobiles : qualité limitée à ${plafond}p';
      }
    }

    // Prête à publier (TikTok, Reels, YouTube…) : MP4 H.264 + AAC, une seule piste audio,
    // pas de pochette ni de piste de chapitres/sous-titres intégrée (refusées par ces plateformes).
    final publiable = o['type'] != 'audio' && (o['compatible'] ?? reglages['compatible']) == true;
    if (publiable) o = {...o, 'compatible': true, 'conteneur': 'mp4'};

    // Pistes audio
    final langue = (o['langue_audio'] ?? reglages['langue_audio']) as String;
    final garderVo = (o['garder_vo'] ?? reglages['garder_vo']) == true && o['type'] != 'audio' && !publiable;
    final (piste, originale, deux) = formats.planAudio(info, langue, garderVo);
    final sel = formats.selecteur(o, piste, originale, deux);
    final tri = formats.tri(o);

    final dossierInfos = Directory('${Natif.dossierCache}/infos')..createSync(recursive: true);
    final cheminInfo = '${dossierInfos.path}/${t.id}.json';
    await File(cheminInfo).writeAsString(jsonEncode(info));
    Directory(t.dossierTravail).createSync(recursive: true);

    // Résolution exacte des formats (tailles, ordre des parties) en Dart si disponible,
    // sinon simulation yt-dlp sans réseau (ex. tests sans liste de formats).
    final conteneur = (o['conteneur'] ?? reglages['conteneur']) as String;
    final resolutionDart = formats.resoudreFormatsSelection(info, o, piste, originale, deux);
    var selUtilise = sel;
    t.parties = [];
    final codecs = <(String?, String?)>[]; // (vcodec, acodec) de chaque partie
    if (resolutionDart != null) {
      selUtilise = resolutionDart.selecteurExact;
      t.parties = List.of(resolutionDart.parties);
      codecs.addAll(resolutionDart.codecs);
    } else {
      final sim = await Natif.executer('${t.id}-sim', [
        '--load-info-json', cheminInfo, '--ignore-config', '--no-warnings',
        '-f', sel, '-S', tri.join(','), '--audio-multistreams', '--merge-output-format', conteneur,
        '-O', '%(requested_formats)j',
        '-O', '%(format_id)s\t%(height)s\t%(language)s\t%(filesize,filesize_approx)s\t%(vcodec)s\t%(acodec)s',
      ]);
      if (t.arret != null) return (false, '', false);
      if (!sim.ok) {
        final (message, passagere) = erreurs.analyser(sim.erreur.isNotEmpty ? sim.erreur : sim.sortie, sim.code);
        return (false, message, passagere);
      }
      final lignesSim = sim.sortie.trim().split('\n');
      List? demandes;
      try {
        final d = jsonDecode(lignesSim.first);
        if (d is List) demandes = d;
      } catch (_) {}
      String libelle(String? hauteur, String? code, bool video) => video
          ? 'Vidéo ${hauteur ?? ''}p'.replaceAll(' p', '')
          : (code != null && code.isNotEmpty && code != 'NA' ? 'Audio ${langues.drapeau(code)} ${langues.nom(code)}' : 'Audio');
      if (demandes != null) {
        for (final f in demandes.cast<Map>()) {
          final video = formats.estVideo(f.cast<String, dynamic>());
          codecs.add((f['vcodec'] as String?, f['acodec'] as String?));
          t.parties.add((
            '${f['format_id']}',
            formats.taille(f.cast<String, dynamic>()),
            libelle('${f['height']}', f['language'] as String?, video),
          ));
        }
      } else if (lignesSim.length > 1) {
        final c = lignesSim[1].split('\t');
        final h = c.length > 1 && c[1] != 'NA' ? c[1] : null;
        String? codec(int i) => c.length > i && c[i].trim() != 'NA' ? c[i].trim() : null;
        codecs.add((codec(4), codec(5)));
        t.parties.add((c[0], c.length > 3 ? int.tryParse(c[3]) ?? 0 : 0, libelle(h, c.length > 2 ? c[2] : null, h != null)));
      }
    }
    // Conversion seulement si YouTube n'a pas fourni directement de l'H.264 / AAC
    final convVideo = publiable && codecs.any((c) => !formats.videoPubliable(c.$1));
    final convAudio = publiable && codecs.any((c) => !formats.audioPubliable(c.$2));
    final conversion = [if (convVideo) formats.argsVideoPubliable, if (convAudio) formats.argsAudioPubliable].join(' ');

    // Description des pistes et messages
    var msg = '';
    String desc;
    if (piste != null) {
      desc = '${langues.drapeau(piste)} ${langues.nom(piste)}';
      if (deux) desc += ' + ${langues.drapeau(originale)} VO';
    } else {
      desc = originale != null ? '${langues.drapeau(originale)} ${langues.nom(originale)}' : 'Piste unique';
      if (langue != 'original' && !langues.memeLangue(originale, langue)) {
        msg = 'Pas de doublage ${langues.nom(langue).toLowerCase()} sur YouTube pour cette vidéo';
      }
    }
    final stDispo = formats.sousTitresDispo(info);
    final secours = piste == null &&
        originale != null &&
        langue != 'original' &&
        !langues.memeLangue(originale, langue) &&
        o['type'] != 'audio' &&
        reglages['sous_titres_secours'] == true &&
        (stDispo.manuels.any((m) => langues.memeLangue(m, langue)) ||
            stDispo.autoNatifs.any((a) => langues.memeLangue(a, langue)));
    if (secours) msg += publiable ? ' → sous-titres en fichier .srt' : ' → sous-titres intégrés';
    if (convVideo) msg += '${msg.isEmpty ? '' : ' · '}Conversion H.264 pour TikTok / YouTube (plus long)';

    // En mode audio seul : si des sous-titres synchronisés sont sélectionnés (ou en téléchargement de playlist
    // quand la vidéo possède des sous-titres YouTube), on les récupère en .srt pour l'onglet Paroles du lecteur.
    // On évite les traductions tlang= (fréquemment refusées en HTTP 429 par YouTube) lorsqu'une piste native existe.
    final stExplicites = o['sous_titres'] as List?;
    var stAudioAuto = false;
    final stAudioLangs = <String>[];
    if (o['type'] == 'audio') {
      if (stExplicites != null) {
        final choisies = stExplicites.cast<String>();
        final dispoManuels = stDispo.manuels;
        final dispoAutoNatifs = stDispo.autoNatifs;
        for (final code in choisies) {
          if (dispoManuels.any((m) => langues.memeLangue(m, code))) {
            stAudioLangs.add(code);
          } else if (o['sous_titres_auto'] == true && dispoAutoNatifs.any((a) => langues.memeLangue(a, code))) {
            stAudioLangs.add(code);
            stAudioAuto = true;
          }
        }
      } else if (reglages['paroles_audio'] != false && (stDispo.manuels.isNotEmpty || stDispo.autoNatifs.isNotEmpty)) {
        final cibleLang = langues.base(piste ?? originale ?? (langue == 'original' ? 'fr' : langue));
        final prefLang = langues.base(langue == 'original' ? 'fr' : langue);
        for (final m in stDispo.manuels) {
          if (langues.memeLangue(m, cibleLang) || langues.memeLangue(m, prefLang)) stAudioLangs.add(m);
        }
        if (stAudioLangs.isEmpty && stDispo.manuels.isNotEmpty) {
          stAudioLangs.add(stDispo.manuels.first);
        }
        if (stAudioLangs.isEmpty && stDispo.autoNatifs.isNotEmpty) {
          stAudioLangs.add(stDispo.autoNatifs.first);
          stAudioAuto = true;
        }
      }
      if (stAudioLangs.isNotEmpty) {
        msg += '${msg.isEmpty ? '' : ' · '}🎤 Paroles synchronisées (.srt)';
      }
    }

    final ch = extraireChapitresInfo(info);
    t
      ..titre = (info['title'] ?? t.titre) as String
      ..miniature = t.miniature ?? analyse.miniature(info)
      ..chaine = (info['channel'] ?? info['uploader'] ?? t.chaine) as String?
      ..duree = (info['duration'] as num?)?.toInt() ?? t.duree
      ..pistes = desc
      ..total = t.parties.fold(0, (a, p) => a + p.$2);
    if (ch.isNotEmpty) t.chapitres = ch;
    // Toujours remplacer : sinon « Accès refusé (403). Nouvelle tentative… » de la tentative
    // précédente reste affiché alors que la reprise télécharge normalement.
    t.message = msg;
    _maj(t);

    final espace = await _verifierEspace(t, o, info);
    if (t.arret != null) return (false, '', false);
    if (espace != null) return (false, espace, false);
    final cmd = _commande(t, o, selUtilise, tri, cheminInfo, piste ?? originale, deux ? originale : null, secours, langue,
        publiable: publiable,
        conversion: conversion,
        stAudioLangs: stAudioLangs,
        stAudioAuto: stAudioAuto,
        chunkSize: info['_source_client'] == 'ANDROID' ? '2M' : '10M');
    return _lancer(t, cmd);
  }

  Future<String?> _verifierEspace(Tache t, Map<String, dynamic> o, Map<String, dynamic> info) async {
    var estimation = t.total;
    // WAV/FLAC peuvent occuper bien plus que la piste audio compressée téléchargée.
    if (o['type'] == 'audio' && const ['wav', 'flac'].contains(o['format_audio'])) {
      estimation = max(estimation, ((info['duration'] as num?)?.ceil() ?? 0) * 48000 * 2 * 4);
    }
    final existant = await compute(_tailleTravail, t.dossierTravail);
    // Sources + fusion/conversion + copie MediaStore ; une marge reste toujours libre.
    final besoin = max(0, estimation * 3 - existant);
    const marge = 50 * 1024 * 1024;
    final libre = await Natif.espaceLibre(travail: true);
    final autres = _reservationsEspace.entries.where((e) => e.key != t.id).fold(0, (n, e) => n + e.value);
    final requis = besoin + autres + marge;
    if (libre < requis) {
      return 'Espace insuffisant : environ ${formaterTaille(requis)} nécessaires pour le téléchargement et le traitement, '
          '${formaterTaille(libre)} libres. Libère de la place puis réessaie.';
    }
    final destination = await Natif.espaceLibre(telechargements: true);
    if (destination < estimation + marge) {
      return 'Espace insuffisant dans Téléchargements : environ ${formaterTaille(estimation + marge)} nécessaires, '
          '${formaterTaille(destination)} libres. Libère de la place puis réessaie.';
    }
    // Recontrôle des réservations après les appels asynchrones (téléchargements simultanés).
    final reserves = _reservationsEspace.entries.where((e) => e.key != t.id).fold(0, (n, e) => n + e.value);
    if (libre < besoin + reserves + marge) return 'Espace réservé aux autres téléchargements. Libère de la place ou réessaie après leur fin.';
    _reservationsEspace[t.id] = besoin;
    return null;
  }

  String _quote(String s) => "'${s.replaceAll("'", "'\"'\"'")}'";

  List<String> _commande(Tache t, Map<String, dynamic> o, String sel, List<String> tri, String cheminInfo,
      String? piste, String? vo, bool secours, String langue,
      {bool publiable = false,
      String conversion = '',
      List<String> stAudioLangs = const [],
      bool stAudioAuto = false,
      String chunkSize = '10M'}) {
    final r = reglages;
    final audio = o['type'] == 'audio';
    final conteneur = (o['conteneur'] ?? r['conteneur']) as String;
    final cmd = <String>[
      '--load-info-json', cheminInfo, '--ignore-config', '--no-simulate',
      // Un échec de sous-titre (HTTP 429 sur timedtext) ne doit jamais abandonner le info.json
      // ni déclencher une ré-extraction web bloquée par YouTube (anti-robot).
      '--ignore-errors',
      '-f', sel, '-S', tri.join(','),
      '-P', t.dossierTravail, '-o', r['modele_nom'] as String,
      '--quiet', '--progress', '--newline', '--no-warnings', '--no-mtime', '--no-playlist',
      '--progress-template', 'download:NEXUS %(progress)j\t%(info.format_id)s',
      '--progress-template', 'postprocess:NEXUSPP %(progress.postprocessor)s\t%(progress.status)s',
      '--print', 'after_move:NEXUSFICHIER %(filepath)s',
      '-N', '${r['fragments']}', '--http-chunk-size', chunkSize,
      '--retries', '10', '--fragment-retries', '10',
      '--retry-sleep', 'http:exp=1:30', '--retry-sleep', 'fragment:exp=1:30',
      '--socket-timeout', '30', '--trim-filenames', '120',
      ...r.argsAuth(),
      ...analyse.argsClientsYoutube(t.url),
    ];
    if ((r['limite_vitesse'] as String).isNotEmpty) cmd.addAll(['-r', r['limite_vitesse']]);
    if (r['metadonnees'] == true) {
      // La piste de chapitres (texte) d'un MP4 fait échouer l'envoi sur TikTok/Instagram.
      cmd.addAll(publiable ? ['--embed-metadata', '--no-embed-chapters'] : ['--embed-metadata', '--embed-chapters']);
    }
    // La pochette intégrée est un 2ᵉ flux vidéo (MJPEG) : « codec non pris en charge » sur les réseaux.
    if (r['miniature'] == true && conteneur != 'webm' && !publiable) cmd.add('--embed-thumbnail');

    if (audio) {
      final fa = (o['format_audio'] ?? r['format_audio']) as String;
      cmd.add('-x');
      if (fa != 'original') {
        cmd.addAll(['--audio-format', fa, '--audio-quality', '${o['qualite_audio'] ?? r['qualite_audio']}']);
      }
      if (stAudioLangs.isNotEmpty) {
        cmd.addAll(['--write-subs', '--sub-langs', stAudioLangs.toSet().join(','), '--sleep-subtitles', '1']);
        if (stAudioAuto) cmd.add('--write-auto-subs');
        cmd.addAll(['--convert-subs', 'srt']);
      }
    } else {
      cmd.addAll(['--audio-multistreams', '--merge-output-format', conteneur]);
      if (piste != null && conteneur != 'webm') {
        // Pistes nommées ; seule la 1re (langue voulue) est « par défaut ».
        String nommer(int i, String nom) =>
            ' -metadata:s:a:$i title=${_quote(nom)} -metadata:s:a:$i handler_name=${_quote(nom)}';
        var pp = nommer(0, langues.nom(piste)).trim();
        if (vo != null) {
          pp += nommer(1, '${langues.nom(vo)} (VO)');
          pp += ' -disposition:a 0 -disposition:a:0 default';
        }
        cmd.addAll(['--postprocessor-args', 'Merger:$pp']);
      }
      if (conversion.isNotEmpty) {
        // Passe ffmpeg sur le fichier final (fusionné, extrait ou fichier unique) avant métadonnées :
        // fonctionne aussi avec --download-sections, où le Merger n'intervient pas.
        cmd.addAll([
          '--use-postprocessor', 'FFmpegCopyStream:when=post_process',
          '--postprocessor-args', 'CopyStream:$conversion',
        ]);
      }
      final sousTitres = <String>[...((o['sous_titres'] as List?) ?? []).cast<String>()];
      if (secours) {
        final b = langues.base(langue);
        sousTitres.addAll([b, '$b-.*']);
      }
      if (sousTitres.isNotEmpty) {
        cmd.addAll(['--write-subs', '--sub-langs', sousTitres.toSet().join(','), '--sleep-subtitles', '1']);
        if (secours || o['sous_titres_auto'] == true) cmd.add('--write-auto-subs');
        cmd.addAll(o['sous_titres_fichier'] == true || publiable ? ['--convert-subs', 'srt'] : ['--embed-subs']);
      }
      if (o['chapitres_separes'] == true) {
        cmd.addAll(['--split-chapters', '-o', 'chapter:%(title)s/%(section_number)02d - %(section_title)s.%(ext)s']);
      }
    }
    if ((o['sponsorblock'] ?? r['sponsorblock']) == true) {
      cmd.addAll(['--sponsorblock-remove', 'sponsor,selfpromo,interaction']);
    }
    final debut = ((o['debut'] ?? '') as String).trim(), fin = ((o['fin'] ?? '') as String).trim();
    if (debut.isNotEmpty || fin.isNotEmpty) {
      cmd.addAll([
        '--download-sections', '*${debut.isEmpty ? '0' : debut}-${fin.isEmpty ? 'inf' : fin}',
        '--force-keyframes-at-cuts',
      ]);
    }
    return cmd;
  }

  Future<(bool, String, bool)> _lancer(Tache t, List<String> cmd) async {
    final erreursLignes = <String>[];
    String? fichier;
    var derniereMaj = 0.0;
    t
      ..statut = 'telechargement'
      ..phase = 'Connexion…';
    _maj(t);
    final r = await Natif.executer(t.id, cmd, ligne: (ligne) {
      if (ligne.startsWith('NEXUS ')) {
        // yt-dlp envoie des dizaines de lignes par seconde : inutile de toutes les décoder
        final m = _maintenant();
        final fin = ligne.contains('"finished"');
        if ((fin || m - derniereMaj > 0.25) && _ligneProgression(t, ligne)) {
          derniereMaj = m;
          _touche(progres: !fin);
        }
      } else if (ligne.startsWith('NEXUSPP ')) {
        _lignePp(t, ligne);
      } else if (ligne.startsWith('NEXUSFICHIER ')) {
        fichier = ligne.substring('NEXUSFICHIER '.length).trim();
      } else if (ligne.trim().isNotEmpty) {
        erreursLignes.add(ligne.trimRight());
        if (erreursLignes.length > 60) erreursLignes.removeAt(0);
      }
    });
    if (t.arret != null || r.annule) return (false, '', false);
    if (r.code == 0 && fichier != null) return (true, '', false);
    var texte = [...erreursLignes, r.erreur].where((s) => s.isNotEmpty).join('\n');
    if (r.code == 0 && fichier == null) texte = texte.isEmpty ? 'Aucun fichier produit.' : texte;
    final (message, passagere) = erreurs.analyser(texte, r.code);
    return (false, message, passagere);
  }

  bool _ligneProgression(Tache t, String ligne) {
    final Map p;
    final brut = ligne.substring('NEXUS '.length);
    final tab = brut.lastIndexOf('\t');
    final formatId = tab >= 0 ? brut.substring(tab + 1).trim() : '';
    try {
      p = jsonDecode(tab >= 0 ? brut.substring(0, tab) : brut) as Map;
    } catch (_) {
      return false;
    }
    final idxBrut = t.parties.indexWhere((part) => part.$1 == formatId);
    final correspond = idxBrut >= 0;
    final idx = correspond ? idxBrut : 0;
    final n = correspond ? max(1, t.parties.length) : 1;
    var totalPart = ((p['total_bytes'] ?? p['total_bytes_estimate'] ?? 0) as num).toInt();
    var fait = ((p['downloaded_bytes'] ?? 0) as num).toInt();
    if (p['status'] == 'finished') {
      totalPart = totalPart == 0 ? fait : totalPart;
      fait = totalPart;
    }
    final tailles = [for (final part in t.parties) part.$2];
    if (correspond && idx < tailles.length && totalPart > 0) tailles[idx] = totalPart;
    double prog;
    if (correspond && t.parties.isNotEmpty && tailles.every((x) => x > 0)) {
      final total = tailles.fold(0, (a, b) => a + b);
      final avant = tailles.take(idx).fold(0, (a, b) => a + b);
      prog = (avant + fait) / total * 100;
      t
        ..total = total
        ..telecharge = avant + fait;
    } else {
      final frac = totalPart > 0 ? fait / totalPart : 0;
      prog = (idx + frac) / n * 100;
      t
        ..telecharge = fait
        ..total = totalPart > 0 ? totalPart : t.total;
    }
    t.progression = (max(t.statut == 'telechargement' ? t.progression : 0, min(prog, 99.5)) * 10).round() / 10;
    t.vitesse = ((p['speed'] ?? 0) as num).toDouble();
    num? eta = p['eta'] as num?;
    if (t.vitesse > 0 && t.total > 0) eta = max(0, (t.total - t.telecharge) / t.vitesse);
    t.eta = eta?.toInt();
    final lib = correspond && idx < t.parties.length ? t.parties[idx].$3 : 'Téléchargement';
    t
      ..phase = n > 1 ? '$lib (${idx + 1}/$n)' : lib
      ..statut = 'telechargement';
    return true;
  }

  void _lignePp(Tache t, String ligne) {
    final c = ligne.substring('NEXUSPP '.length).trim().split('\t');
    if (c.length > 1 && c[1] == 'started' && c[0] != 'MoveFiles') {
      t
        ..statut = 'traitement'
        ..phase = '${phasesPp[c[0]] ?? c[0]}…'
        ..vitesse = 0
        ..eta = null
        ..progression = max(t.progression, 99.5);
      _touche();
    }
  }
}

int _tailleTemporairesIsolat((String, String, Set<String>) a) {
  final (travail, infos, garder) = a;
  var n = 0;
  int taille(Directory d) {
    var x = 0;
    try {
      for (final f in d.listSync(recursive: true).whereType<File>()) {
        x += f.lengthSync();
      }
    } catch (_) {}
    return x;
  }

  try {
    for (final d in Directory(travail).listSync().whereType<Directory>()) {
      if (!garder.contains(d.uri.pathSegments.where((s) => s.isNotEmpty).last)) n += taille(d);
    }
  } catch (_) {}
  final i = Directory(infos);
  if (i.existsSync()) n += taille(i);
  return n;
}

String formaterTaille(num octets) {
  if (octets <= 0) return '—';
  const unites = ['o', 'Ko', 'Mo', 'Go', 'To'];
  var v = octets.toDouble();
  var i = 0;
  while (v >= 1024 && i < unites.length - 1) {
    v /= 1024;
    i++;
  }
  return '${v.toStringAsFixed(v >= 100 || i == 0 ? 0 : 1).replaceAll('.', ',')} ${unites[i]}';
}

String formaterDuree(num? s) {
  if (s == null) return '';
  final t = s.toInt();
  final h = t ~/ 3600, m = (t % 3600) ~/ 60, sec = t % 60;
  String d(int x) => x.toString().padLeft(2, '0');
  return h > 0 ? '$h:${d(m)}:${d(sec)}' : '$m:${d(sec)}';
}

final gestionnaire = Gestionnaire();

/// Playlist locale persistée hors-ligne dans les réglages pour organiser la médiathèque.
class PlaylistLocale {
  final String id;
  final String nom;
  final List<String> tacheIds;
  final int cree;

  const PlaylistLocale({
    required this.id,
    required this.nom,
    this.tacheIds = const [],
    this.cree = 0,
  });

  Map<String, dynamic> versJson() => {
    'id': id,
    'nom': nom,
    'tache_ids': tacheIds,
    'cree': cree,
  };

  factory PlaylistLocale.depuis(Map d) => PlaylistLocale(
    id: (d['id'] ?? '').toString(),
    nom: (d['nom'] ?? '').toString(),
    tacheIds: [
      for (final id in (d['tache_ids'] as List? ?? const []))
        if (id != null && id.toString().isNotEmpty) id.toString(),
    ],
    cree: (d['cree'] as num?)?.toInt() ?? 0,
  );

  PlaylistLocale copie({String? nom, List<String>? tacheIds}) => PlaylistLocale(
    id: id,
    nom: nom ?? this.nom,
    tacheIds: tacheIds ?? this.tacheIds,
    cree: cree,
  );
}

/// Opérations CRUD sur les playlists locales stockées dans `reglages['playlists_locales']`.
abstract final class PlaylistsLocales {
  static List<PlaylistLocale> tout() {
    final brut = reglages['playlists_locales'];
    if (brut is! List) return [];
    return [
      for (final elem in brut)
        if (elem is Map && (elem['id'] ?? '').toString().isNotEmpty) PlaylistLocale.depuis(elem),
    ];
  }

  static PlaylistLocale? parId(String id) {
    for (final p in tout()) {
      if (p.id == id) return p;
    }
    return null;
  }

  static void _ecrire(List<PlaylistLocale> liste) {
    reglages['playlists_locales'] = [for (final p in liste) p.versJson()];
  }

  static PlaylistLocale creer(String nom, {List<String> tacheIds = const []}) {
    final propre = nom.trim();
    final unifies = <String>[];
    for (final id in tacheIds) {
      if (id.isNotEmpty && !unifies.contains(id)) unifies.add(id);
    }
    final p = PlaylistLocale(
      id: 'pl_${_id()}',
      nom: propre.isEmpty ? 'Nouvelle playlist' : propre,
      tacheIds: unifies,
      cree: DateTime.now().millisecondsSinceEpoch,
    );
    _ecrire([...tout(), p]);
    return p;
  }

  static bool renommer(String playlistId, String nouveauNom) {
    final propre = nouveauNom.trim();
    if (propre.isEmpty) return false;
    final liste = tout();
    var modifie = false;
    final maj = [
      for (final p in liste)
        if (p.id == playlistId)
          (() {
            modifie = true;
            return p.copie(nom: propre);
          })()
        else
          p,
    ];
    if (modifie) _ecrire(maj);
    return modifie;
  }

  static void supprimer(String playlistId) {
    final liste = tout();
    final maj = [for (final p in liste) if (p.id != playlistId) p];
    if (maj.length != liste.length) _ecrire(maj);
  }

  static void ajouter(String playlistId, Iterable<String> tacheIds) {
    final liste = tout();
    var change = false;
    final maj = [
      for (final p in liste)
        if (p.id == playlistId)
          (() {
            final ids = List<String>.from(p.tacheIds);
            for (final tid in tacheIds) {
              if (tid.isNotEmpty && !ids.contains(tid)) {
                ids.add(tid);
                change = true;
              }
            }
            return p.copie(tacheIds: ids);
          })()
        else
          p,
    ];
    if (change) _ecrire(maj);
  }

  static void retirer(String playlistId, Iterable<String> tacheIds) {
    final cible = tacheIds.toSet();
    if (cible.isEmpty) return;
    final liste = tout();
    var change = false;
    final maj = [
      for (final p in liste)
        if (p.id == playlistId)
          (() {
            final ids = [for (final tid in p.tacheIds) if (!cible.contains(tid)) tid];
            if (ids.length != p.tacheIds.length) change = true;
            return p.copie(tacheIds: ids);
          })()
        else
          p,
    ];
    if (change) _ecrire(maj);
  }

  static void definirElements(String playlistId, List<String> tacheIds) {
    final liste = tout();
    final propres = <String>[];
    for (final id in tacheIds) {
      if (id.isNotEmpty && !propres.contains(id)) propres.add(id);
    }
    var change = false;
    final maj = [
      for (final p in liste)
        if (p.id == playlistId)
          (() {
            change = true;
            return p.copie(tacheIds: propres);
          })()
        else
          p,
    ];
    if (change) _ecrire(maj);
  }

  static void retirerPartout(String tacheId) {
    if (tacheId.isEmpty) return;
    final liste = tout();
    var change = false;
    final maj = [
      for (final p in liste)
        if (p.tacheIds.contains(tacheId))
          (() {
            change = true;
            return p.copie(tacheIds: [for (final id in p.tacheIds) if (id != tacheId) id]);
          })()
        else
          p,
    ];
    if (change) _ecrire(maj);
  }

  static List<Tache> tachesDe(PlaylistLocale p, List<Tache> source) {
    final parId = {for (final t in source) t.id: t};
    return [for (final id in p.tacheIds) ?parId[id]];
  }
}

int _tailleTravail(String chemin) => Gestionnaire._tailleDossier(Directory(chemin));

List<Tache> _decoderTaches(Object? brut) => [
  for (final d in brut as List) Tache.depuis(Map<String, dynamic>.from(d as Map)),
];
