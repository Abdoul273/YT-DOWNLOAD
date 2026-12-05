/// Onglet Vidéo : coller un lien, choisir la piste audio, la qualité, télécharger.
/// Gère aussi les playlists/chaînes et les lots de plusieurs liens.
library;

import 'dart:math' show max, min;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../moteur/analyse.dart' as analyse;
import '../moteur/formats.dart' show Qualite;
import '../moteur/gouts.dart';
import '../moteur/langues.dart' as langues;
import '../moteur/reglages.dart';
import '../moteur/taches.dart';
import 'apercu.dart';
import 'etat.dart';
import 'lecteur.dart';
import 'theme.dart';

/// Convertit une saisie `ss`, `m:ss` ou `h:mm:ss` en secondes, ou `null` si invalide.
int? parserHorodatage(String brut) {
  final t = brut.trim();
  if (t.isEmpty) return null;
  final parts = t.split(':');
  if (parts.length > 3) return null;
  var total = 0;
  for (var i = 0; i < parts.length; i++) {
    final v = int.tryParse(parts[i].trim());
    if (v == null || v < 0) return null;
    if (i > 0 && v >= 60) return null;
    total = total * 60 + v;
  }
  return total;
}

/// Formate un nombre de secondes en `m:ss` ou `h:mm:ss`.
String formaterHorodatage(int sec) {
  final s = sec < 0 ? 0 : sec;
  final h = s ~/ 3600;
  final m = (s % 3600) ~/ 60;
  final r = (s % 60).toString().padLeft(2, '0');
  return h > 0 ? '$h:${m.toString().padLeft(2, '0')}:$r' : '$m:$r';
}

bool _ajoutEnCours = false;

/// Même confirmation pour une vidéo, une playlist ou un lot ; les liens répétés sont ignorés.
Future<List<Tache>> _ajouterAvecConfirmation(BuildContext context, List<Ajout> elements, Map<String, dynamic> options) async {
  if (_ajoutEnCours) return [];
  _ajoutEnCours = true;
  try {
    final uniques = <String, Ajout>{};
    for (final e in elements) {
      uniques.putIfAbsent(Gestionnaire.cleVideo(e.url), () => e);
    }
    final doublons = <Tache>[];
    for (final e in uniques.values) {
      final d = await gestionnaire.doublon(e.url, (options['type'] ?? reglages['type']) as String);
      if (d != null) doublons.add(d);
    }
    if (!context.mounted) return [];
    var retelcharger = false;
    if (doublons.isNotEmpty) {
      final seule = uniques.length == 1 ? doublons.first : null;
      final terminees = doublons.where((t) => t.statut == 'termine').length;
      final action = await showDialog<String>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(seule != null ? (terminees == 1 ? 'Déjà téléchargé' : 'Déjà dans la file') : 'Téléchargements déjà présents'),
          content: SingleChildScrollView(child: Text(seule != null
              ? '${seule.titre}\n\n${terminees == 1 ? 'Tu peux lire le fichier existant ou télécharger une autre version avec les options choisies.' : 'Cette vidéo est déjà en attente, en cours ou en pause.'}'
              : '${doublons.length} téléchargement${doublons.length > 1 ? 's' : ''} déjà présent${doublons.length > 1 ? 's' : ''} sur ${uniques.length}. '
                  'Ignore-les pour économiser tes données. Les téléchargements déjà dans la file ne seront pas ajoutés une seconde fois.')),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Annuler')),
            if (seule != null)
              TextButton(onPressed: () => Navigator.pop(ctx, 'ouvrir'), child: Text(terminees == 1 ? 'Lire' : 'Voir la file')),
            if (terminees > 0)
              TextButton(onPressed: () => Navigator.pop(ctx, 'retelcharger'),
                  child: Text(seule != null ? 'Télécharger à nouveau' : 'Inclure les fichiers déjà téléchargés')),
            if (seule == null)
              FilledButton(onPressed: () => Navigator.pop(ctx, 'ignorer'), child: const Text('Ignorer les doublons')),
          ],
        ),
      );
      if (!context.mounted || action == null) return [];
      if (action == 'ouvrir') {
        if (seule!.statut == 'termine') {
          ouvrirLecteur(context, [seule], 0);
        } else {
          onglet.value = 2;
        }
        return [];
      }
      retelcharger = action == 'retelcharger';
    }
    final ajoutees = await gestionnaire.ajouter(uniques.values.toList(), options, retelcharger: retelcharger);
    if (!context.mounted) return ajoutees;
    final ignores = elements.length - ajoutees.length;
    toast(context, ajoutees.isEmpty ? 'Aucun téléchargement ajouté' :
        '${ajoutees.length} téléchargement${ajoutees.length > 1 ? 's' : ''} ajouté${ajoutees.length > 1 ? 's' : ''}'
        '${ignores > 0 ? ' · $ignores doublon${ignores > 1 ? 's' : ''} ignoré${ignores > 1 ? 's' : ''}' : ''}');
    if (ajoutees.isNotEmpty) onglet.value = 2;
    return ajoutees;
  } catch (e) {
    if (context.mounted) toast(context, 'Impossible d’ajouter les téléchargements : $e', erreur: true);
    return [];
  } finally {
    _ajoutEnCours = false;
  }
}

class PageVideo extends StatefulWidget {
  final Object? resultatInitial;
  const PageVideo({super.key, @visibleForTesting this.resultatInitial});
  @override
  State<PageVideo> createState() => _PageVideoState();
}

class _PageVideoState extends State<PageVideo> {
  final _champ = TextEditingController();
  bool _charge = false;
  String? _erreur;
  late Object? _resultat = widget.resultatInitial; // ResumeVideo | Playlist | List<String> (lot)
  int _jeton = 0;

  @override
  void initState() {
    super.initState();
    lienAAnalyser.addListener(_lienRecu);
    WidgetsBinding.instance.addPostFrameCallback((_) => _lienRecu());
  }

  @override
  void dispose() {
    lienAAnalyser.removeListener(_lienRecu);
    _champ.dispose();
    super.dispose();
  }

  void _lienRecu() {
    final t = lienAAnalyser.value;
    if (t == null) return;
    lienAAnalyser.value = null;
    _champ.text = t;
    _analyser();
  }

  Future<void> _coller() async {
    final d = await Clipboard.getData(Clipboard.kTextPlain);
    if (d?.text == null || d!.text!.trim().isEmpty) {
      if (mounted) toast(context, 'Presse-papiers vide', erreur: true);
      return;
    }
    _champ.text = d.text!.trim();
    _analyser();
  }

  Future<void> _analyser() async {
    FocusScope.of(context).unfocus();
    final texte = _champ.text.trim();
    if (texte.isEmpty) return;
    final liens = extraireLiens(texte);
    final jeton = ++_jeton;
    if (liens.length > 1) {
      setState(() {
        _resultat = liens;
        _erreur = null;
      });
      return;
    }
    setState(() {
      _charge = true;
      _erreur = null;
      _resultat = null;
    });
    try {
      final r = await analyse.analyser(liens.isNotEmpty ? liens.first : texte);
      if (mounted && jeton == _jeton) setState(() => _resultat = r);
      if (r is analyse.ResumeVideo) {
        gouts.signal('analyse', url: r.url, titre: r.titre, chaine: r.chaine, chaineId: r.info['channel_id'] as String?);
      }
    } catch (e) {
      if (mounted && jeton == _jeton) setState(() => _erreur = '$e');
    } finally {
      if (mounted && jeton == _jeton) setState(() => _charge = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    final r = _resultat;
    return ListView(
      padding: EdgeInsets.fromLTRB(16, 8, 16, 120 + MediaQuery.paddingOf(context).bottom),
      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
      children: [
        Verre(
          padding: const EdgeInsets.fromLTRB(16, 18, 16, 16),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('Télécharger', style: TextStyle(fontSize: 24, fontWeight: FontWeight.w800, color: c.t1)),
            const SizedBox(height: 2),
            Text('Doublage français en piste principale, VO en bonus.', style: TextStyle(color: c.t2, fontSize: 13)),
            const SizedBox(height: 14),
            TextField(
              controller: _champ,
              onSubmitted: (_) => _analyser(),
              textInputAction: TextInputAction.go,
              keyboardType: TextInputType.url,
              minLines: 1,
              maxLines: 4,
              style: TextStyle(color: c.t1, fontSize: 14.5),
              decoration: InputDecoration(
                hintText: 'Lien YouTube, playlist, chaîne… ou plusieurs liens',
                hintStyle: TextStyle(color: c.t3, fontSize: 14),
                filled: true,
                fillColor: c.verre2,
                prefixIcon: Icon(Icons.link_rounded, color: c.t3),
                suffixIcon: _champ.text.isEmpty
                    ? null
                    : IconButton(
                        icon: Icon(Icons.close_rounded, color: c.t3),
                        onPressed: () => setState(() {
                          _champ.clear();
                          _resultat = null;
                          _erreur = null;
                        }),
                      ),
                border: OutlineInputBorder(borderRadius: BorderRadius.circular(16), borderSide: BorderSide(color: c.trait)),
                enabledBorder:
                    OutlineInputBorder(borderRadius: BorderRadius.circular(16), borderSide: BorderSide(color: c.trait)),
                focusedBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(16), borderSide: BorderSide(color: c.indigo, width: 1.5)),
              ),
              onChanged: (_) => setState(() {}),
            ),
            const SizedBox(height: 12),
            Row(children: [
              BoutonVerre(icone: Icons.content_paste_rounded, texte: 'Coller', onTap: _coller),
              const SizedBox(width: 10),
              Expanded(child: BoutonGrad('Analyser', icone: Icons.auto_awesome_rounded, charge: _charge, onTap: _analyser)),
            ]),
          ]),
        ),
        const SizedBox(height: 16),
        AnimatedSwitcher(
          duration: const Duration(milliseconds: 350),
          switchInCurve: Curves.easeOutCubic,
          transitionBuilder: (w, a) => FadeTransition(
            opacity: a,
            child: SlideTransition(position: Tween(begin: const Offset(0, 0.04), end: Offset.zero).animate(a), child: w),
          ),
          child: _erreur != null
              ? _Erreur(_erreur!, key: const ValueKey('erreur'), onReessayer: _analyser)
              : _charge
                  ? const _Squelette(key: ValueKey('charge'))
                  : r is analyse.ResumeVideo
                      ? _VueVideo(r, key: ValueKey(r.url))
                      : r is analyse.Playlist
                          ? _VuePlaylist(r, key: ValueKey(r.url))
                          : r is List<String>
                              ? _VueLot(r, key: ValueKey(r.join()))
                              : const _Astuces(key: ValueKey('vide')),
        ),
      ],
    );
  }
}

class _Erreur extends StatelessWidget {
  final String message;
  final VoidCallback onReessayer;
  const _Erreur(this.message, {super.key, required this.onReessayer});
  @override
  Widget build(BuildContext context) {
    final c = context.c;
    return Verre(
      teinte: c.rouge.withAlpha(25),
      bordure: Border.all(color: c.rouge.withAlpha(90)),
      child: Row(children: [
        Icon(Icons.error_outline_rounded, color: c.rouge),
        const SizedBox(width: 12),
        Expanded(child: Text(message, style: TextStyle(color: c.t1))),
        IconButton(onPressed: onReessayer, icon: Icon(Icons.refresh_rounded, color: c.t2)),
      ]),
    );
  }
}

class _Squelette extends StatelessWidget {
  const _Squelette({super.key});
  @override
  Widget build(BuildContext context) {
    final c = context.c;
    Widget barre(double l, [double h = 12]) => Container(
        width: l, height: h, decoration: BoxDecoration(color: c.verre3, borderRadius: BorderRadius.circular(8)));
    return Verre(
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        AspectRatio(
            aspectRatio: 16 / 9,
            child: Container(decoration: BoxDecoration(color: c.verre3, borderRadius: BorderRadius.circular(16)))),
        const SizedBox(height: 14),
        barre(260, 16),
        const SizedBox(height: 8),
        barre(160),
        const SizedBox(height: 16),
        Text('Analyse des pistes audio et des qualités…', style: TextStyle(color: c.t3, fontSize: 12.5)),
      ]),
    );
  }
}

class _Astuces extends StatelessWidget {
  const _Astuces({super.key});
  @override
  Widget build(BuildContext context) {
    final c = context.c;
    Widget ligne(IconData i, String t, String s) => Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Container(
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(color: c.indigo.withAlpha(30), borderRadius: BorderRadius.circular(12)),
              child: Icon(i, size: 18, color: c.indigo),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(t, style: TextStyle(fontWeight: FontWeight.w700, color: c.t1)),
                Text(s, style: TextStyle(color: c.t2, fontSize: 12.5)),
              ]),
            ),
          ]),
        );
    return Verre(
      child: Column(children: [
        ligne(Icons.translate_rounded, 'Pistes doublées', "Quand YouTube propose un doublage (humain ou IA), il passe en piste principale."),
        ligne(Icons.subtitles_outlined, 'Pas de doublage ?', 'VO + sous-titres français intégrés, traduits par YouTube si besoin.'),
        ligne(Icons.share_rounded, 'Partager vers YT-NEXUS', "Depuis l'app YouTube : Partager → YT-NEXUS."),
        ligne(Icons.playlist_play_rounded, 'Playlists et chaînes', 'Colle le lien, coche les vidéos, tout part en file.'),
      ]),
    );
  }
}

// ── Vidéo seule ───────────────────────────────────────────────────────
class _VueVideo extends StatefulWidget {
  final analyse.ResumeVideo v;
  const _VueVideo(this.v, {super.key});
  @override
  State<_VueVideo> createState() => _VueVideoState();
}

class _VueVideoState extends State<_VueVideo> {
  late String _type = reglages['type'];
  late String _langue; // code de piste ou "original"
  late bool _garderVo = reglages['garder_vo'];
  late String _qualite = reglages['qualite'];
  late String _conteneur = reglages['conteneur'];
  late bool _compatible = reglages['compatible'] == true;
  late String _formatAudio = reglages['format_audio'];
  final Set<String> _sousTitres = {};
  bool _stAuto = false, _stFichier = false, _chapitres = false;
  bool _parolesInit = false;
  late bool _sponsor = reglages['sponsorblock'];
  final _debut = TextEditingController(), _fin = TextEditingController();
  final _positionApercu = ValueNotifier<Duration?>(null);
  late double _plageDebut = 0;
  late double _plageFin = (widget.v.duree ?? 0).toDouble();

  @override
  void initState() {
    super.initState();
    final v = widget.v;
    _langue = v.pisteVoulue ?? (reglages['langue_audio'] == 'original' ? 'original' : (v.originale ?? 'original'));
    // Qualité par défaut : la meilleure disponible sous le réglage
    final qs = v.qualitesPour(null).$1;
    final h = int.tryParse(_qualite);
    if (h != null && qs.isNotEmpty && !qs.any((q) => q.hauteur == h)) {
      final sous = qs.where((q) => q.hauteur <= h);
      _qualite = sous.isNotEmpty ? '${sous.first.hauteur}' : '${qs.last.hauteur}';
    }
    if (_type == 'audio') _preselectionnerParolesAudio();
  }

  void _preselectionnerParolesAudio() {
    if (_parolesInit) return;
    _parolesInit = true;
    if (reglages['paroles_audio'] == false) return;
    final v = widget.v;
    final st = v.sousTitres;
    final vo = langues.base(v.originale ?? (st.autoNatifs.isNotEmpty ? st.autoNatifs.first : 'en'));
    final pref = langues.base(reglages['langue_audio'] == 'original' ? vo : (reglages['langue_audio'] as String));
    if (st.manuels.isNotEmpty) {
      for (final m in st.manuels) {
        if (langues.memeLangue(m, vo) || langues.memeLangue(m, pref)) _sousTitres.add(m);
      }
      if (_sousTitres.isEmpty) _sousTitres.add(st.manuels.first);
    } else if (st.autoNatifs.isNotEmpty) {
      // Pré-sélectionner uniquement la piste ASR native (HTTP 200) afin d'éviter les
      // traductions tlang= fréquemment bloquées en HTTP 429 par YouTube.
      _stAuto = true;
      _sousTitres.add(st.autoNatifs.first);
    }
  }

  @override
  void dispose() {
    _debut.dispose();
    _fin.dispose();
    _positionApercu.dispose();
    super.dispose();
  }

  void _appliquerPlage(double debut, double fin, int dureeTotal) {
    final maxD = dureeTotal.toDouble();
    final d = debut.clamp(0.0, max(0.0, fin - 1)).round();
    final f = fin.clamp(min(maxD, (d + 1).toDouble()), maxD).round();
    setState(() {
      _plageDebut = d.toDouble();
      _plageFin = f.toDouble();
      if (d <= 0 && f >= dureeTotal) {
        _debut.text = '';
        _fin.text = '';
      } else {
        _debut.text = d <= 0 ? '' : formaterHorodatage(d);
        _fin.text = f >= dureeTotal ? '' : formaterHorodatage(f);
      }
    });
  }

  void _synchroniserDepuisChamps(int dureeTotal) {
    final d = (parserHorodatage(_debut.text) ?? 0).clamp(0, max(0, dureeTotal - 1));
    final f = (parserHorodatage(_fin.text) ?? dureeTotal).clamp(min(dureeTotal, d + 1), dureeTotal);
    setState(() {
      _plageDebut = d.toDouble();
      _plageFin = f.toDouble();
    });
  }

  bool get _sansDoublage =>
      reglages['langue_audio'] != 'original' &&
      widget.v.pisteVoulue == null &&
      !langues.memeLangue(widget.v.originale, reglages['langue_audio']);

  Future<void> _telecharger() async {
    final v = widget.v;
    final langue = _langue == 'original' || _langue == v.originale ? 'original' : _langue;
    final ajoutees = await _ajouterAvecConfirmation(context, [
      Ajout(v.url, titre: v.titre, miniature: v.miniature, chaine: v.chaine, duree: v.duree)
    ], {
      'type': _type,
      'qualite': _qualite,
      'conteneur': _conteneur,
      'compatible': _compatible,
      'format_audio': _formatAudio,
      // langue voulue : la piste choisie ; si VO choisie alors qu'aucun doublage n'existe, on garde
      // le réglage pour déclencher les sous-titres de secours
      'langue_audio': langue == 'original' && _sansDoublage ? reglages['langue_audio'] : langue,
      'garder_vo': _garderVo,
      'sous_titres': _sousTitres.toList(),
      'sous_titres_auto': _stAuto,
      'sous_titres_fichier': _stFichier,
      'chapitres_separes': _chapitres,
      'sponsorblock': _sponsor,
      'debut': _debut.text,
      'fin': _fin.text,
    });
    if (ajoutees.isNotEmpty) {
      gouts.signal('telechargement', url: v.url, titre: v.titre, chaine: v.chaine, chaineId: v.info['channel_id'] as String?);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    final v = widget.v;
    final piste = _langue == 'original' ? v.originale : _langue;
    final (qualites, tailleAudio) = v.qualitesPour(piste);
    final doublee = _langue != 'original' && _langue != v.originale;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Verre(
        padding: const EdgeInsets.all(12),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Apercu(v, positionCourante: _positionApercu),
          Padding(
            padding: const EdgeInsets.fromLTRB(4, 12, 4, 4),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(v.titre, style: TextStyle(fontSize: 16.5, fontWeight: FontWeight.w700, color: c.t1, height: 1.3)),
              const SizedBox(height: 6),
              Text(
                [
                  v.chaine,
                  formaterVues(v.vues),
                  if (v.date != null && v.date!.length == 8) '${v.date!.substring(6)}/${v.date!.substring(4, 6)}/${v.date!.substring(0, 4)}',
                ].where((s) => s != null && s.isNotEmpty).join(' · '),
                style: TextStyle(color: c.t2, fontSize: 12.5),
              ),
              if (v.playlist != null) ...[
                const SizedBox(height: 10),
                BoutonVerre(
                    icone: Icons.playlist_play_rounded,
                    texte: 'Ouvrir la playlist',
                    onTap: () => ouvrirLien(v.playlist!)),
              ],
            ]),
          ),
        ]),
      ),
      const SizedBox(height: 12),
      if (v.direct)
        Padding(
          padding: const EdgeInsets.only(bottom: 12),
          child: _Bandeau(Icons.live_tv_rounded, c.rouge, 'Direct en cours : attends la fin du live pour le télécharger.'),
        ),
      Verre(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Etiquette('Format'),
          Row(children: [
            Expanded(
                child: Puce('🎬  Vidéo',
                    choisie: _type == 'video', onTap: () => setState(() => _type = 'video'))),
            const SizedBox(width: 10),
            Expanded(
                child: Puce('🎧  Audio seul',
                    choisie: _type == 'audio',
                    onTap: () => setState(() {
                          _type = 'audio';
                          _preselectionnerParolesAudio();
                        }))),
          ]),
          const SizedBox(height: 18),
          Etiquette('Piste audio', fin: Text('${v.pistes.length} piste${v.pistes.length > 1 ? 's' : ''}', style: mono(context, taille: 11, couleur: c.t3))),
          if (_sansDoublage)
            Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: _Bandeau(
                Icons.subtitles_outlined,
                c.ambre,
                'Pas de doublage ${langues.nom(reglages['langue_audio']).toLowerCase()} pour cette vidéo'
                '${reglages['sous_titres_secours'] == true && _type == 'video' ? ' → VO + sous-titres intégrés' : ''}.',
              ),
            ),
          Wrap(spacing: 8, runSpacing: 8, children: [
            for (final p in v.pistes)
              Puce('${p.drapeau} ${p.nom}',
                  sous: p.genre,
                  choisie: _langue == p.code || (_langue == 'original' && p.originale),
                  onTap: () => setState(() => _langue = p.originale ? 'original' : p.code)),
            if (v.pistes.isEmpty) Puce('🌐 Piste unique', choisie: true, onTap: () {}),
          ]),
          if (doublee && _type == 'video' && !_compatible)
            _Interrupteur('Garder la VO en 2ᵉ piste', '${langues.drapeau(v.originale)} ${v.originaleNom ?? 'Originale'}',
                _garderVo, (x) => setState(() => _garderVo = x)),
          const SizedBox(height: 14),
          if (_type == 'video') ...[
            const Etiquette('Qualité'),
            Wrap(spacing: 8, runSpacing: 8, children: [
              for (final q in qualites)
                Puce(q.libelle,
                    badge: q.hdr ? 'HDR' : q.badge,
                    sous: formaterTaille(q.taille),
                    choisie: _qualite == '${q.hauteur}',
                    onTap: () => setState(() => _qualite = '${q.hauteur}')),
              if (qualites.isEmpty) Puce('Meilleure', choisie: true, onTap: () {}),
            ]),
            const SizedBox(height: 16),
            _Interrupteur('Prête à publier', 'TikTok, Reels, YouTube : MP4 H.264 + AAC, sans erreur de codec',
                _compatible, (x) => setState(() => _compatible = x)),
            if (!_compatible) ...[
              const SizedBox(height: 10),
              const Etiquette('Conteneur'),
              Wrap(spacing: 8, runSpacing: 8, children: [
                for (final (k, l, s) in const [('mp4', 'MP4', 'compatible'), ('mkv', 'MKV', 'pistes nommées'), ('webm', 'WebM', 'VP9/AV1')])
                  Puce(l, sous: s, choisie: _conteneur == k, onTap: () => setState(() => _conteneur = k)),
              ]),
            ],
          ] else ...[
            const Etiquette('Format audio'),
            Wrap(spacing: 8, runSpacing: 8, children: [
              for (final (k, l) in const [('mp3', 'MP3'), ('m4a', 'M4A'), ('opus', 'Opus'), ('flac', 'FLAC'), ('wav', 'WAV'), ('original', 'Original')])
                Puce(l, choisie: _formatAudio == k, onTap: () => setState(() => _formatAudio = k)),
            ]),
            const SizedBox(height: 6),
            Text('≈ ${formaterTaille(tailleAudio)}', style: mono(context, taille: 11, couleur: c.t3)),
            const SizedBox(height: 16),
            Etiquette(
              'Paroles & sous-titres synchronisés',
              fin: Text(
                v.sousTitres.manuels.isNotEmpty
                    ? '${v.sousTitres.manuels.length} langue${v.sousTitres.manuels.length > 1 ? 's' : ''}'
                    : (v.sousTitres.auto ? 'Auto YouTube' : 'LRCLIB / NetEase'),
                style: mono(context, taille: 11, couleur: v.sousTitres.manuels.isNotEmpty ? c.vert : c.indigo),
              ),
            ),
            if (v.sousTitres.manuels.isNotEmpty) ...[
              _Bandeau(
                Icons.lyrics_rounded,
                c.vert,
                'Sous-titres synchronisés disponibles pour cet audio ! '
                '${_sousTitres.isNotEmpty ? 'Ils seront téléchargés (.srt) et joueront directement dans l’onglet Paroles du lecteur.' : 'Sélectionne une langue ci-dessous pour les jouer dans l’onglet Paroles.'}',
              ),
              const SizedBox(height: 10),
              Wrap(spacing: 8, runSpacing: 8, children: [
                for (final code in v.sousTitres.manuels)
                  Puce('${langues.drapeau(code)} ${langues.nom(code)}',
                      badge: 'SYNC',
                      choisie: _sousTitres.contains(code),
                      onTap: () => setState(() => _sousTitres.contains(code) ? _sousTitres.remove(code) : _sousTitres.add(code))),
              ]),
              if (v.sousTitres.auto)
                _Interrupteur('Inclure aussi la traduction auto YouTube', 'Sous-titres synchronisés générés par YouTube', _stAuto,
                    (x) => setState(() => _stAuto = x)),
            ] else if (v.sousTitres.auto) ...[
              _Bandeau(
                Icons.subtitles_rounded,
                c.indigo,
                'Sous-titres synchronisés automatiques disponibles sur YouTube pour cet audio — '
                '${_stAuto && _sousTitres.isNotEmpty ? 'activés : ce sont eux qui joueront dans l’onglet Paroles du lecteur.' : 'active-les pour les afficher dans l’onglet Paroles du lecteur.'}',
              ),
              const SizedBox(height: 10),
              Wrap(spacing: 8, runSpacing: 8, children: [
                for (final code in <String>{
                  ...v.sousTitres.autoNatifs,
                  if (v.sousTitres.autoNatifs.isEmpty) langues.base(v.originale ?? 'en'),
                  if (v.sousTitres.autoNatifs.isEmpty && v.sousTitres.autoFr) 'fr',
                })
                  Puce(
                    '${langues.drapeau(code)} ${langues.nom(code)} (auto)',
                    choisie: _stAuto && _sousTitres.contains(code),
                    onTap: () => setState(() {
                      if (_stAuto && _sousTitres.contains(code)) {
                        _sousTitres.remove(code);
                        if (_sousTitres.isEmpty) _stAuto = false;
                      } else {
                        _stAuto = true;
                        _sousTitres.add(code);
                      }
                    }),
                  ),
              ]),
            ] else
              _Bandeau(
                Icons.music_note_rounded,
                c.t2,
                'Aucun sous-titre YouTube sur cet audio : l’onglet Paroles du lecteur cherchera automatiquement les paroles synchronisées (mot-à-mot) sur LRCLIB et NetEase.',
              ),
          ],
        ]),
      ),
      const SizedBox(height: 12),
      Verre(
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
        child: Theme(
          data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
          child: ExpansionTile(
            iconColor: c.t2,
            collapsedIconColor: c.t3,
            title: Text('Options avancées', style: TextStyle(fontWeight: FontWeight.w700, color: c.t1, fontSize: 14.5)),
            subtitle: Text(
              _debut.text.isNotEmpty || _fin.text.isNotEmpty
                  ? 'Extrait ${_debut.text.isEmpty ? '0:00' : _debut.text} → ${_fin.text.isEmpty ? (v.duree != null ? formaterHorodatage(v.duree!) : 'fin') : _fin.text}'
                  : 'Sous-titres, extrait, chapitres, SponsorBlock',
              style: TextStyle(
                color: _debut.text.isNotEmpty || _fin.text.isNotEmpty ? c.cyan : c.t3,
                fontSize: 12,
              ),
            ),
            childrenPadding: const EdgeInsets.fromLTRB(12, 0, 12, 14),
            expandedCrossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (_type == 'video') ...[
                const Etiquette('Sous-titres'),
                if (v.sousTitres.manuels.isEmpty)
                  Text('Aucun sous-titre manuel${v.sousTitres.auto ? ' (automatiques disponibles)' : ''}.',
                      style: TextStyle(color: c.t3, fontSize: 12.5))
                else
                  Wrap(spacing: 8, runSpacing: 8, children: [
                    for (final code in v.sousTitres.manuels)
                      Puce('${langues.drapeau(code)} ${langues.nom(code)}',
                          choisie: _sousTitres.contains(code),
                          onTap: () => setState(() => _sousTitres.contains(code) ? _sousTitres.remove(code) : _sousTitres.add(code))),
                  ]),
                if (v.sousTitres.auto)
                  _Interrupteur('Inclure les sous-titres automatiques', 'Traduits par YouTube', _stAuto,
                      (x) => setState(() => _stAuto = x)),
                _Interrupteur('Fichier .srt séparé', 'Au lieu de les intégrer à la vidéo', _stFichier,
                    (x) => setState(() => _stFichier = x)),
                if (v.chapitres > 0)
                  _Interrupteur('Découper par chapitres', '${v.chapitres} chapitres → un fichier chacun', _chapitres,
                      (x) => setState(() => _chapitres = x)),
              ],
              _Interrupteur('SponsorBlock', 'Retirer sponsors, autopromo, rappels d’abonnement', _sponsor,
                  (x) => setState(() => _sponsor = x)),
              const SizedBox(height: 10),
              if (v.duree != null && v.duree! > 1 && !v.direct) ...[
                Etiquette(
                  'Extrait',
                  fin: Row(mainAxisSize: MainAxisSize.min, children: [
                    Text(
                      '${formaterHorodatage(_plageDebut.round())} – ${formaterHorodatage(_plageFin.round())} '
                      '(${formaterHorodatage((_plageFin - _plageDebut).round())})',
                      style: mono(context, taille: 11, couleur: c.cyan),
                    ),
                    if (_debut.text.isNotEmpty || _fin.text.isNotEmpty) ...[
                      const SizedBox(width: 8),
                      InkWell(
                        borderRadius: BorderRadius.circular(8),
                        onTap: () => _appliquerPlage(0, v.duree!.toDouble(), v.duree!),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                          child: Text('Tout', style: TextStyle(color: c.indigo, fontSize: 11.5, fontWeight: FontWeight.w700)),
                        ),
                      ),
                    ],
                  ]),
                ),
                SliderTheme(
                  data: SliderTheme.of(context).copyWith(
                    activeTrackColor: c.indigo,
                    inactiveTrackColor: c.trait2,
                    thumbColor: c.cyan,
                    overlayColor: c.indigo.withAlpha(45),
                    rangeValueIndicatorShape: const PaddleRangeSliderValueIndicatorShape(),
                    valueIndicatorColor: c.indigo,
                    valueIndicatorTextStyle: const TextStyle(color: Colors.white, fontSize: 11.5, fontWeight: FontWeight.w700),
                  ),
                  child: Builder(builder: (_) {
                    final maxD = v.duree!.toDouble();
                    final debut = _plageDebut.clamp(0.0, max(0.0, maxD - 1.0)).toDouble();
                    final fin = _plageFin.clamp(min(maxD, debut + 1.0), maxD).toDouble();
                    return RangeSlider(
                      values: RangeValues(debut, fin),
                      min: 0,
                      max: maxD,
                      labels: RangeLabels(
                        formaterHorodatage(debut.round()),
                        formaterHorodatage(fin.round()),
                      ),
                      onChanged: (plage) => _appliquerPlage(plage.start, plage.end, v.duree!),
                    );
                  }),
                ),
                ValueListenableBuilder<Duration?>(
                  valueListenable: _positionApercu,
                  builder: (_, pos, _) {
                    final sec = pos?.inSeconds;
                    return Padding(
                      padding: const EdgeInsets.only(bottom: 10),
                      child: Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Text(
                            sec != null ? 'Aperçu : ${formaterHorodatage(sec)}' : 'Lance l’aperçu pour capturer la position',
                            style: TextStyle(color: sec != null ? c.cyan : c.t3, fontSize: 11.5, fontWeight: FontWeight.w600),
                          ),
                          _BoutonCaptureTemps(
                            icone: Icons.first_page_rounded,
                            texte: 'Début ici',
                            actif: sec != null,
                            couleur: c.indigo,
                            onTap: sec == null
                                ? null
                                : () {
                                    HapticFeedback.selectionClick();
                                    _appliquerPlage(sec.toDouble(), max(_plageFin, sec + 1.0), v.duree!);
                                  },
                          ),
                          _BoutonCaptureTemps(
                            icone: Icons.last_page_rounded,
                            texte: 'Fin ici',
                            actif: sec != null,
                            couleur: c.violet,
                            onTap: sec == null
                                ? null
                                : () {
                                    HapticFeedback.selectionClick();
                                    _appliquerPlage(min(_plageDebut, max(0.0, sec - 1.0)), sec.toDouble(), v.duree!);
                                  },
                          ),
                        ],
                      ),
                    );
                  },
                ),
                Row(children: [
                  Expanded(
                    child: _ChampTemps(_debut, 'Début (0:00)', onChanged: (_) => _synchroniserDepuisChamps(v.duree!)),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: _ChampTemps(_fin, 'Fin (${formaterHorodatage(v.duree!)})', onChanged: (_) => _synchroniserDepuisChamps(v.duree!)),
                  ),
                ]),
              ] else ...[
                const Etiquette('Extrait'),
                Row(children: [
                  Expanded(child: _ChampTemps(_debut, 'Début (0:30)')),
                  const SizedBox(width: 10),
                  Expanded(child: _ChampTemps(_fin, 'Fin (2:15)')),
                ]),
              ],
            ],
          ),
        ),
      ),
      const SizedBox(height: 16),
      BoutonGrad(
        _type == 'audio'
            ? 'Télécharger l’audio'
            : 'Télécharger ${qualites.where((q) => '${q.hauteur}' == _qualite).map((Qualite q) => q.libelle).firstOrNull ?? ''}',
        icone: Icons.download_rounded,
        onTap: v.direct ? null : _telecharger,
      ),
    ]);
  }
}

class _Bandeau extends StatelessWidget {
  final IconData icone;
  final Color couleur;
  final String texte;
  const _Bandeau(this.icone, this.couleur, this.texte);
  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: couleur.withAlpha(28),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: couleur.withAlpha(80)),
        ),
        child: Row(children: [
          Icon(icone, size: 18, color: couleur),
          const SizedBox(width: 10),
          Expanded(child: Text(texte, style: TextStyle(color: context.c.t1, fontSize: 12.5))),
        ]),
      );
}

class _Interrupteur extends StatelessWidget {
  final String titre, sous;
  final bool valeur;
  final ValueChanged<bool> onChanged;
  const _Interrupteur(this.titre, this.sous, this.valeur, this.onChanged);
  @override
  Widget build(BuildContext context) {
    final c = context.c;
    return InkWell(
      borderRadius: BorderRadius.circular(12),
      onTap: () => onChanged(!valeur),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Row(children: [
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(titre, style: TextStyle(fontWeight: FontWeight.w600, color: c.t1, fontSize: 14)),
              Text(sous, style: TextStyle(color: c.t3, fontSize: 12)),
            ]),
          ),
          Switch(value: valeur, onChanged: onChanged),
        ]),
      ),
    );
  }
}

class _BoutonCaptureTemps extends StatelessWidget {
  final IconData icone;
  final String texte;
  final bool actif;
  final Color couleur;
  final VoidCallback? onTap;
  const _BoutonCaptureTemps({
    required this.icone,
    required this.texte,
    required this.actif,
    required this.couleur,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    return Material(
      color: Colors.transparent,
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: onTap,
        child: AnimatedOpacity(
          opacity: actif ? 1.0 : 0.45,
          duration: const Duration(milliseconds: 160),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
            decoration: BoxDecoration(
              color: couleur.withAlpha(c.sombre ? 34 : 20),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: couleur.withAlpha(c.sombre ? 105 : 75)),
            ),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              Icon(icone, size: 15, color: couleur),
              const SizedBox(width: 4),
              Text(texte, style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700, color: c.t1)),
            ]),
          ),
        ),
      ),
    );
  }
}

class _ChampTemps extends StatelessWidget {
  final TextEditingController ctrl;
  final String indice;
  final ValueChanged<String>? onChanged;
  const _ChampTemps(this.ctrl, this.indice, {this.onChanged});
  @override
  Widget build(BuildContext context) {
    final c = context.c;
    return TextField(
      controller: ctrl,
      keyboardType: TextInputType.datetime,
      onChanged: onChanged,
      style: mono(context, taille: 13, couleur: c.t1),
      decoration: InputDecoration(
        hintText: indice,
        hintStyle: TextStyle(color: c.t3, fontSize: 13),
        isDense: true,
        filled: true,
        fillColor: c.verre2,
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: BorderSide(color: c.trait)),
        enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: BorderSide(color: c.trait)),
      ),
    );
  }
}

// ── Options rapides (playlist, lot) ───────────────────────────────────
class _OptionsRapides extends StatelessWidget {
  final String type, qualite;
  final ValueChanged<String> onType, onQualite;
  const _OptionsRapides(this.type, this.qualite, this.onType, this.onQualite);
  @override
  Widget build(BuildContext context) {
    final c = context.c;
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Row(children: [
        Expanded(child: Puce('🎬  Vidéo', choisie: type == 'video', onTap: () => onType('video'))),
        const SizedBox(width: 10),
        Expanded(
          child: Puce(
            reglages['format_audio'] == 'original'
                ? '🎧  Audio'
                : '🎧  Audio (${(reglages['format_audio'] as String).toUpperCase()})',
            choisie: type == 'audio',
            onTap: () => onType('audio'),
          ),
        ),
      ]),
      if (type == 'video') ...[
        const SizedBox(height: 12),
        Wrap(spacing: 8, runSpacing: 8, children: [
          for (final (k, l) in const [('best', 'Max'), ('2160', '4K'), ('1440', '2K'), ('1080', '1080p'), ('720', '720p'), ('480', '480p')])
            Puce(l, choisie: qualite == k, onTap: () => onQualite(k)),
        ]),
      ],
      const SizedBox(height: 10),
      Text(
        'Piste : ${langues.drapeau(reglages['langue_audio'])} ${reglages['langue_audio'] == 'original' ? 'VO' : langues.nom(reglages['langue_audio'])}'
        '${reglages['garder_vo'] == true ? ' + VO' : ''} · ${(reglages['conteneur'] as String).toUpperCase()} — modifiable dans Réglages',
        style: TextStyle(color: c.t3, fontSize: 12),
      ),
    ]);
  }
}

class _VuePlaylist extends StatefulWidget {
  final analyse.Playlist p;
  const _VuePlaylist(this.p, {super.key});
  @override
  State<_VuePlaylist> createState() => _VuePlaylistState();
}

class _VuePlaylistState extends State<_VuePlaylist> {
  late final Set<int> _choisies = {for (var i = 0; i < widget.p.entrees.length; i++) i};
  late String _type = reglages['type'], _qualite = reglages['qualite'];
  int _affichees = 50; // les grosses playlists s'affichent par tranches pour rester fluides
  final _filtreCtrl = TextEditingController();
  final _plageDe = TextEditingController();
  final _plageA = TextEditingController();
  String _requete = '';
  bool _plageOuverte = false;

  @override
  void dispose() {
    _filtreCtrl.dispose();
    _plageDe.dispose();
    _plageA.dispose();
    super.dispose();
  }

  List<({int index, analyse.Entree entree})> _filtrerEntrees() {
    final entrees = widget.p.entrees;
    final q = _requete.trim().toLowerCase();
    return [
      for (var i = 0; i < entrees.length; i++)
        if (q.isEmpty ||
            entrees[i].titre.toLowerCase().contains(q) ||
            (entrees[i].chaine ?? '').toLowerCase().contains(q))
          (index: i, entree: entrees[i]),
    ];
  }

  void _appliquerPlage(int de1Based, int a1Based, {String mode = 'remplacer'}) {
    final total = widget.p.entrees.length;
    if (total == 0) return;
    final lo = min(de1Based, a1Based).clamp(1, total);
    final hi = max(de1Based, a1Based).clamp(1, total);
    final cibles = [for (var i = lo - 1; i < hi; i++) i];
    setState(() {
      if (mode == 'remplacer') {
        _choisies
          ..clear()
          ..addAll(cibles);
      } else if (mode == 'ajouter') {
        _choisies.addAll(cibles);
      } else {
        _choisies.removeAll(cibles);
      }
    });
    HapticFeedback.selectionClick();
    final libelle = mode == 'retirer' ? 'décochées' : 'sélectionnées';
    toast(context, '${cibles.length} vidéo${cibles.length > 1 ? 's' : ''} $libelle (#$lo–#$hi)');
  }

  Future<void> _telecharger() async {
    final p = widget.p;
    final elements = [
      for (final i in _choisies.toList()..sort())
        if (p.entrees[i].url != null)
          Ajout(p.entrees[i].url!,
              titre: p.entrees[i].titre,
              miniature: p.entrees[i].miniature,
              chaine: p.entrees[i].chaine,
              duree: p.entrees[i].duree,
              groupe: p.titre)
    ];
    await _ajouterAvecConfirmation(context, elements, {'type': _type, 'qualite': _qualite});
  }

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    final p = widget.p;
    final filtrees = _filtrerEntrees();
    final toutVisibles = filtrees.isNotEmpty && filtrees.every((x) => _choisies.contains(x.index));

    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Verre(
        child: Row(children: [
          Miniature(p.miniature, largeur: 110),
          const SizedBox(width: 12),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(p.titre,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontWeight: FontWeight.w700, color: c.t1, fontSize: 15.5)),
              if (p.chaine != null) Text(p.chaine!, style: TextStyle(color: c.t2, fontSize: 12.5)),
              Text('${p.entrees.length} vidéos', style: mono(context, taille: 11.5, couleur: c.indigo)),
            ]),
          ),
        ]),
      ),
      const SizedBox(height: 12),
      Verre(child: _OptionsRapides(_type, _qualite, (x) => setState(() => _type = x), (x) => setState(() => _qualite = x))),
      const SizedBox(height: 12),
      TextField(
        controller: _filtreCtrl,
        onChanged: (v) => setState(() => _requete = v),
        style: TextStyle(color: c.t1),
        decoration: InputDecoration(
          hintText: 'Filtrer la playlist (${p.entrees.length} vidéos)…',
          hintStyle: TextStyle(color: c.t3, fontSize: 13.5),
          prefixIcon: Icon(Icons.filter_list_rounded, color: c.t3),
          suffixIcon: _requete.isEmpty
              ? null
              : IconButton(
                  tooltip: 'Effacer le filtre',
                  icon: Icon(Icons.close_rounded, color: c.t3, size: 19),
                  onPressed: () {
                    _filtreCtrl.clear();
                    setState(() => _requete = '');
                  },
                ),
          filled: true,
          fillColor: c.verre2,
          isDense: true,
          border: OutlineInputBorder(borderRadius: BorderRadius.circular(14), borderSide: BorderSide(color: c.trait)),
          enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(14), borderSide: BorderSide(color: c.trait)),
        ),
      ),
      const SizedBox(height: 8),
      Row(children: [
        Expanded(
          child: Text(
            _requete.trim().isNotEmpty
                ? '${_choisies.length} cochées · ${filtrees.length} affichées / ${p.entrees.length}'
                : '${_choisies.length} / ${p.entrees.length} sélectionnées',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(color: c.t2, fontSize: 12.5),
          ),
        ),
        if (p.entrees.length > 1)
          TextButton.icon(
            onPressed: () => setState(() => _plageOuverte = !_plageOuverte),
            icon: Icon(Icons.linear_scale_rounded, size: 17, color: _plageOuverte ? c.cyan : c.t2),
            label: Text('Plage', style: TextStyle(color: _plageOuverte ? c.cyan : c.t2)),
          ),
        TextButton(
          onPressed: filtrees.isEmpty
              ? null
              : () => setState(() {
                    if (toutVisibles) {
                      for (final x in filtrees) {
                        _choisies.remove(x.index);
                      }
                    } else {
                      for (final x in filtrees) {
                        _choisies.add(x.index);
                      }
                    }
                  }),
          child: Text(
            _requete.trim().isNotEmpty
                ? (toutVisibles ? 'Décocher filtrées' : 'Cocher filtrées')
                : (toutVisibles ? 'Tout décocher' : 'Tout cocher'),
          ),
        ),
      ]),
      AnimatedSize(
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOutCubic,
        child: !_plageOuverte
            ? const SizedBox.shrink()
            : Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: Verre(
                  padding: const EdgeInsets.all(12),
                  rayon: 16,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Etiquette('Sélection rapide par plage'),
                      Wrap(spacing: 8, runSpacing: 8, children: [
                        Puce('1–10', onTap: () => _appliquerPlage(1, min(10, p.entrees.length))),
                        if (p.entrees.length > 10)
                          Puce('1–25', onTap: () => _appliquerPlage(1, min(25, p.entrees.length))),
                        if (p.entrees.length > 25)
                          Puce('26–50', onTap: () => _appliquerPlage(26, min(50, p.entrees.length))),
                        if (p.entrees.length > 50)
                          Puce('51–100', onTap: () => _appliquerPlage(51, min(100, p.entrees.length))),
                      ]),
                      const SizedBox(height: 10),
                      Row(children: [
                        Expanded(
                          child: TextField(
                            controller: _plageDe,
                            keyboardType: TextInputType.number,
                            style: mono(context, taille: 13, couleur: c.t1),
                            decoration: InputDecoration(
                              hintText: 'De # (1)',
                              hintStyle: TextStyle(color: c.t3, fontSize: 12.5),
                              isDense: true,
                              filled: true,
                              fillColor: c.verre2,
                              border: OutlineInputBorder(borderRadius: BorderRadius.circular(10), borderSide: BorderSide(color: c.trait)),
                            ),
                          ),
                        ),
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 8),
                          child: Text('→', style: TextStyle(color: c.t2, fontWeight: FontWeight.w700)),
                        ),
                        Expanded(
                          child: TextField(
                            controller: _plageA,
                            keyboardType: TextInputType.number,
                            style: mono(context, taille: 13, couleur: c.t1),
                            decoration: InputDecoration(
                              hintText: 'À # (${p.entrees.length})',
                              hintStyle: TextStyle(color: c.t3, fontSize: 12.5),
                              isDense: true,
                              filled: true,
                              fillColor: c.verre2,
                              border: OutlineInputBorder(borderRadius: BorderRadius.circular(10), borderSide: BorderSide(color: c.trait)),
                            ),
                          ),
                        ),
                      ]),
                      const SizedBox(height: 10),
                      Wrap(spacing: 8, runSpacing: 8, children: [
                        BoutonVerre(
                          icone: Icons.done_all_rounded,
                          texte: 'Sélectionner',
                          couleur: c.indigo,
                          onTap: () {
                            final d = int.tryParse(_plageDe.text.trim()) ?? 1;
                            final f = int.tryParse(_plageA.text.trim()) ?? p.entrees.length;
                            _appliquerPlage(d, f, mode: 'remplacer');
                          },
                        ),
                        BoutonVerre(
                          icone: Icons.add_rounded,
                          texte: 'Ajouter',
                          couleur: c.cyan,
                          onTap: () {
                            final d = int.tryParse(_plageDe.text.trim()) ?? 1;
                            final f = int.tryParse(_plageA.text.trim()) ?? p.entrees.length;
                            _appliquerPlage(d, f, mode: 'ajouter');
                          },
                        ),
                        BoutonVerre(
                          icone: Icons.remove_rounded,
                          texte: 'Retirer',
                          couleur: c.ambre,
                          onTap: () {
                            final d = int.tryParse(_plageDe.text.trim()) ?? 1;
                            final f = int.tryParse(_plageA.text.trim()) ?? p.entrees.length;
                            _appliquerPlage(d, f, mode: 'retirer');
                          },
                        ),
                      ]),
                    ],
                  ),
                ),
              ),
      ),
      Verre(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: filtrees.isEmpty
            ? Padding(
                padding: const EdgeInsets.symmetric(vertical: 24, horizontal: 12),
                child: Text(
                  'Aucune vidéo ne correspond à « $_requete ».',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: c.t3, fontSize: 13),
                ),
              )
            : Column(children: [
                for (var k = 0; k < filtrees.length && k < _affichees; k++)
                  Builder(builder: (_) {
                    final idx = filtrees[k].index;
                    final item = filtrees[k].entree;
                    final coche = _choisies.contains(idx);
                    return InkWell(
                      onTap: () => setState(() => coche ? _choisies.remove(idx) : _choisies.add(idx)),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                        child: Row(children: [
                          Checkbox(
                            value: coche,
                            onChanged: (_) => setState(() => coche ? _choisies.remove(idx) : _choisies.add(idx)),
                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
                          ),
                          Miniature(item.miniature, largeur: 96, rayon: 10, texteDuree: formaterDuree(item.duree)),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                              Text(
                                '#${idx + 1} · ${item.titre}',
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(color: c.t1, fontSize: 13.5, fontWeight: FontWeight.w600),
                              ),
                              if (item.chaine != null && item.chaine!.isNotEmpty)
                                Text(item.chaine!, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(color: c.t3, fontSize: 11)),
                            ]),
                          ),
                        ]),
                      ),
                    );
                  }),
                if (filtrees.length > _affichees)
                  TextButton.icon(
                    onPressed: () => setState(() => _affichees += 100),
                    icon: const Icon(Icons.expand_more_rounded),
                    label: Text('Afficher plus (${filtrees.length - _affichees} restantes)'),
                  ),
              ]),
      ),
      const SizedBox(height: 16),
      BoutonGrad('Télécharger ${_choisies.length} vidéo${_choisies.length > 1 ? 's' : ''}',
          icone: Icons.download_rounded, onTap: _choisies.isEmpty ? null : _telecharger),
    ]);
  }
}

class _VueLot extends StatefulWidget {
  final List<String> liens;
  const _VueLot(this.liens, {super.key});
  @override
  State<_VueLot> createState() => _VueLotState();
}

class _VueLotState extends State<_VueLot> {
  late String _type = reglages['type'], _qualite = reglages['qualite'];

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Verre(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Etiquette('Lot de ${widget.liens.length} liens'),
          for (final l in widget.liens)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 3),
              child: Row(children: [
                Icon(Icons.link_rounded, size: 15, color: c.t3),
                const SizedBox(width: 8),
                Expanded(child: Text(l, maxLines: 1, overflow: TextOverflow.ellipsis, style: mono(context, taille: 11.5))),
              ]),
            ),
        ]),
      ),
      const SizedBox(height: 12),
      Verre(child: _OptionsRapides(_type, _qualite, (x) => setState(() => _type = x), (x) => setState(() => _qualite = x))),
      const SizedBox(height: 16),
      BoutonGrad('Tout télécharger', icone: Icons.download_rounded, onTap: () =>
        _ajouterAvecConfirmation(context, [for (final l in widget.liens) Ajout(l)], {'type': _type, 'qualite': _qualite})),
    ]);
  }
}
