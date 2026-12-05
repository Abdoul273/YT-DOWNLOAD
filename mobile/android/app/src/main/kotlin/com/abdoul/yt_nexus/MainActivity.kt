package com.abdoul.yt_nexus

import android.content.BroadcastReceiver
import android.content.ContentUris
import android.content.ContentValues
import android.content.Context
import android.app.PendingIntent
import android.app.PictureInPictureParams
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.ActivityInfo
import android.content.pm.PackageInstaller
import android.content.res.Configuration
import android.media.AudioManager
import android.media.audiofx.BassBoost
import android.media.audiofx.Equalizer
import android.media.audiofx.LoudnessEnhancer
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.net.Uri
import android.os.Bundle
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.os.StatFs
import android.provider.MediaStore
import android.provider.Settings
import android.util.Rational
import android.view.WindowManager
import android.webkit.MimeTypeMap
import androidx.core.content.FileProvider
import com.yausername.ffmpeg.FFmpeg
import com.yausername.youtubedl_android.YoutubeDL
import com.yausername.youtubedl_android.YoutubeDLException
import com.yausername.youtubedl_android.YoutubeDLRequest
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.BufferedReader
import java.io.File
import java.io.InputStreamReader
import java.util.UUID
import java.util.concurrent.Executors

/**
 * Pont entre Flutter et yt-dlp embarqué (youtubedl-android : Python + yt-dlp + ffmpeg).
 * La logique (choix des pistes, file, relances) vit côté Dart ; ici on exécute
 * yt-dlp, on relaie ses lignes et on range les fichiers dans Téléchargements.
 */
class MainActivity : FlutterActivity() {
    private val pool = Executors.newCachedThreadPool()
    private val principal = Handler(Looper.getMainLooper())
    private var evenements: EventChannel.EventSink? = null
    private var partageEnAttente: String? = null
    private var telechargementsEnAttente = false
    @Volatile private var pret = false
    private var pipAuto = false
    private var pipRatio = 16.0 / 9.0
    private var egaliseur: Equalizer? = null
    private var basses: BassBoost? = null
    private var amplificateur: LoudnessEnhancer? = null
    private val recepteurEcran = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            if (intent?.action == Intent.ACTION_SCREEN_OFF) {
                emettre(mapOf("type" to "ecranEteint"))
            }
        }
    }
    private var recepteurEcranEnregistre = false

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val messager = flutterEngine.dartExecutor.binaryMessenger
        MethodChannel(messager, "yt_nexus/natif").setMethodCallHandler { appel, res -> traiter(appel, res) }
        ServiceTelechargement.ecouteur = { emettre(it) }
        ServiceLecture.ecouteur = { emettre(it) }
        RecepteurInstallation.ecouteur = { emettre(it) }
        EventChannel(messager, "yt_nexus/evenements").setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, sink: EventChannel.EventSink?) {
                evenements = sink
            }

            override fun onCancel(arguments: Any?) {
                evenements = null
            }
        })
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        partageEnAttente = textePartage(intent)
        telechargementsEnAttente = intent?.getBooleanExtra("ouvrirTelechargements", false) == true
        try {
            val filtre = IntentFilter(Intent.ACTION_SCREEN_OFF)
            if (android.os.Build.VERSION.SDK_INT >= 33) {
                registerReceiver(recepteurEcran, filtre, RECEIVER_NOT_EXPORTED)
            } else {
                registerReceiver(recepteurEcran, filtre)
            }
            recepteurEcranEnregistre = true
        } catch (_: Throwable) {
        }
    }

    override fun onDestroy() {
        if (recepteurEcranEnregistre) {
            try {
                unregisterReceiver(recepteurEcran)
            } catch (_: Throwable) {
            }
            recepteurEcranEnregistre = false
        }
        try {
            egaliseur?.release()
            basses?.release()
            amplificateur?.release()
        } catch (_: Throwable) {
        }
        egaliseur = null
        basses = null
        amplificateur = null
        super.onDestroy()
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        if (intent.getBooleanExtra("ouvrirTelechargements", false)) {
            telechargementsEnAttente = evenements == null
            emettre(mapOf("type" to "telechargements"))
        }
        textePartage(intent)?.let { emettre(mapOf("type" to "partage", "texte" to it)) }
    }

    // ── image dans l'image ──────────────────────────────────────────────
    private fun paramsPip(): PictureInPictureParams.Builder {
        // Android refuse les rapports extrêmes
        val r = pipRatio.coerceIn(0.45, 2.3)
        val b = PictureInPictureParams.Builder().setAspectRatio(Rational((r * 1000).toInt(), 1000))
        if (android.os.Build.VERSION.SDK_INT >= 31) b.setAutoEnterEnabled(pipAuto)
        return b
    }

    override fun onUserLeaveHint() {
        super.onUserLeaveHint()
        // Android 12+ entre tout seul (setAutoEnterEnabled) ; avant, on le fait ici
        if (pipAuto && android.os.Build.VERSION.SDK_INT < 31) {
            try {
                enterPictureInPictureMode(paramsPip().build())
            } catch (e: Exception) {
            }
        }
    }

    override fun onPictureInPictureModeChanged(actif: Boolean, config: Configuration) {
        super.onPictureInPictureModeChanged(actif, config)
        emettre(mapOf("type" to "pip", "actif" to actif))
    }

    private fun typeReseau(): String {
        val cm = getSystemService(ConnectivityManager::class.java)
        val c = cm.getNetworkCapabilities(cm.activeNetwork) ?: return "aucun"
        return when {
            c.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) || c.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) ->
                if (c.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED)) "wifi" else "mobile"
            c.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) -> "mobile"
            else -> "autre"
        }
    }

    private fun textePartage(intent: Intent?): String? {
        if (intent?.action != Intent.ACTION_SEND) return null
        return intent.getStringExtra(Intent.EXTRA_TEXT)
    }

    private fun emettre(e: Map<String, Any?>) {
        principal.post { evenements?.success(e) }
    }

    private fun repondre(res: MethodChannel.Result, valeur: Any?) = principal.post { res.success(valeur) }
    private fun echouer(res: MethodChannel.Result, msg: String?) = principal.post { res.error("erreur", msg, null) }

    private fun enFond(res: MethodChannel.Result, travail: () -> Any?) {
        pool.execute {
            // Throwable et pas Exception : une Error (ExceptionInInitializerError, UnsatisfiedLinkError…)
            // levée dans un thread du pool tuerait toute l'app au lieu d'être renvoyée à Flutter.
            try {
                repondre(res, travail())
            } catch (e: Throwable) {
                echouer(res, e.message ?: e.toString())
            }
        }
    }

    private fun traiter(appel: MethodCall, res: MethodChannel.Result) {
        when (appel.method) {
            "init" -> enFond(res) { initialiser() }
            "notificationInitiale" -> {
                res.success(telechargementsEnAttente)
                telechargementsEnAttente = false
            }
            "partageInitial" -> {
                res.success(partageEnAttente)
                partageEnAttente = null
            }
            "executer" -> executer(appel, res)
            "arreter" -> res.success(YoutubeDL.getInstance().destroyProcessById(appel.argument<String>("id")!!))
            "majYtdlp" -> enFond(res) {
                val canal = if (appel.argument<Boolean>("nightly") == true) YoutubeDL.UpdateChannel.NIGHTLY
                else YoutubeDL.UpdateChannel.STABLE
                val statut = YoutubeDL.getInstance().updateYoutubeDL(applicationContext, canal)
                mapOf(
                    "statut" to (statut?.name ?: "INCONNU"),
                    "version" to YoutubeDL.getInstance().versionName(applicationContext),
                )
            }
            "publier" -> enFond(res) {
                publier(File(appel.argument<String>("dossier")!!), appel.argument<String>("sousDossier") ?: "")
            }
            "existe" -> enFond(res) { existe(Uri.parse(appel.argument<String>("uri")!!)) }
            "ouvrirStockage" -> lancer(Intent(Settings.ACTION_INTERNAL_STORAGE_SETTINGS), res)
            "espaceLibre" -> enFond(res) {
                val dossier = if (appel.argument<Boolean>("telechargements") == true) {
                    Environment.getExternalStorageDirectory()
                } else if (appel.argument<Boolean>("travail") == true) {
                    getExternalFilesDir("travail") ?: File(filesDir, "travail")
                } else filesDir
                StatFs(dossier.absolutePath).availableBytes
            }
            "supprimerFichier" -> enFond(res) {
                contentResolver.delete(Uri.parse(appel.argument<String>("uri")!!), null, null) > 0
            }
            "renommerFichier" -> enFond(res) {
                renommerFichier(Uri.parse(appel.argument<String>("uri")!!), appel.argument<String>("nouveauNom")!!)
            }
            "extraireAudio" -> enFond(res) {
                extraireAudio(
                    Uri.parse(appel.argument<String>("uri")!!),
                    appel.argument<String>("titre") ?: "audio",
                    appel.argument<String>("format") ?: "mp3",
                )
            }
            "etatStockage" -> enFond(res) {
                val extStat = StatFs(Environment.getExternalStorageDirectory().absolutePath)
                mapOf(
                    "libre" to extStat.availableBytes,
                    "total" to extStat.totalBytes,
                    "fichiers" to listerFichiersMediaStore(),
                )
            }
            "ouvrir" -> {
                val i = Intent(Intent.ACTION_VIEW).apply {
                    setDataAndType(Uri.parse(appel.argument<String>("uri")!!), appel.argument<String>("mime") ?: "*/*")
                    addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
                }
                lancer(Intent.createChooser(i, "Ouvrir avec"), res)
            }
            "partager" -> {
                val i = Intent(Intent.ACTION_SEND).apply {
                    type = appel.argument<String>("mime") ?: "*/*"
                    putExtra(Intent.EXTRA_STREAM, Uri.parse(appel.argument<String>("uri")!!))
                    addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                }
                lancer(Intent.createChooser(i, "Partager"), res)
            }
            "ouvrirLien" -> lancer(Intent(Intent.ACTION_VIEW, Uri.parse(appel.argument<String>("url")!!)), res)
            "service" -> {
                ServiceTelechargement.mettreAJour(
                    this,
                    appel.argument<Boolean>("actif") == true,
                    appel.argument<String>("titre") ?: "",
                    appel.argument<String>("texte") ?: "",
                    appel.argument<Int>("progression") ?: -1,
                    appel.argument<List<String>>("lignes") ?: emptyList(),
                )
                res.success(null)
            }
            "notifier" -> {
                ServiceTelechargement.notifierFin(
                    this, appel.argument<String>("titre") ?: "", appel.argument<String>("texte") ?: "",
                )
                res.success(null)
            }
            "media" -> {
                @Suppress("UNCHECKED_CAST")
                ServiceLecture.mettreAJour(this, appel.arguments as Map<String, Any?>)
                res.success(null)
            }
            "mediaArreter" -> {
                ServiceLecture.arreter(this)
                res.success(null)
            }
            "pip" -> {
                pipRatio = appel.argument<Double>("ratio") ?: pipRatio
                try {
                    enterPictureInPictureMode(paramsPip().build())
                    res.success(true)
                } catch (e: Exception) {
                    res.success(false)
                }
            }
            "pipAuto" -> {
                pipAuto = appel.argument<Boolean>("actif") == true
                pipRatio = appel.argument<Double>("ratio") ?: pipRatio
                try {
                    setPictureInPictureParams(paramsPip().build())
                } catch (e: Exception) {
                }
                res.success(null)
            }
            "reseau" -> res.success(typeReseau())
            "orientationLecteur" -> {
                // -1 rend la main au système ; 0 capteur libre, 1 portrait, 2 paysage deux sens.
                requestedOrientation = when (appel.argument<Int>("mode")) {
                    -1 -> ActivityInfo.SCREEN_ORIENTATION_UNSPECIFIED
                    1 -> ActivityInfo.SCREEN_ORIENTATION_PORTRAIT
                    2 -> ActivityInfo.SCREEN_ORIENTATION_SENSOR_LANDSCAPE
                    else -> ActivityInfo.SCREEN_ORIENTATION_FULL_SENSOR
                }
                res.success(null)
            }
            "luminosite" -> {
                // -1 : rend la main au réglage du système
                val v = appel.argument<Double>("valeur")
                val attrs = window.attributes
                if (v != null) {
                    attrs.screenBrightness = if (v < 0) WindowManager.LayoutParams.BRIGHTNESS_OVERRIDE_NONE
                    else v.toFloat().coerceIn(0.01f, 1f)
                    window.attributes = attrs
                }
                val actuelle = window.attributes.screenBrightness
                res.success(
                    if (actuelle >= 0) actuelle.toDouble().coerceIn(0.0, 1.0)
                    else try {
                        val resId = resources.getIdentifier("config_screenBrightnessSettingMaximum", "integer", "android")
                        val maxSys = if (resId != 0) resources.getInteger(resId).coerceAtLeast(255) else 255
                        val brut = Settings.System.getInt(contentResolver, Settings.System.SCREEN_BRIGHTNESS)
                        val norm = brut.toDouble() / maxSys.toDouble()
                        (if (norm > 1.0 && brut <= 4095) brut / 4095.0 else norm).coerceIn(0.0, 1.0)
                    } catch (e: Exception) {
                        0.5
                    },
                )
            }
            "volume" -> {
                val am = getSystemService(AudioManager::class.java)
                val min = if (android.os.Build.VERSION.SDK_INT >= 28) am.getStreamMinVolume(AudioManager.STREAM_MUSIC) else 0
                val max = am.getStreamMaxVolume(AudioManager.STREAM_MUSIC).coerceAtLeast(min + 1)
                val v = appel.argument<Double>("valeur")
                if (v != null) {
                    val cible = Math.round(min + v.coerceIn(0.0, 1.0) * (max - min)).toInt().coerceIn(min, max)
                    am.setStreamVolume(AudioManager.STREAM_MUSIC, cible, 0)
                }
                val cur = am.getStreamVolume(AudioManager.STREAM_MUSIC)
                res.success(((cur - min).toDouble() / (max - min).toDouble()).coerceIn(0.0, 1.0))
            }
            "lireTexte" -> enFond(res) {
                contentResolver.openInputStream(Uri.parse(appel.argument<String>("uri")!!))?.use {
                    it.readBytes().toString(Charsets.UTF_8)
                }
            }
            "installerApk" -> {
                // Android demande une autorisation par app avant d'installer un APK
                if (!packageManager.canRequestPackageInstalls()) {
                    lancer(Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES, Uri.parse("package:$packageName")), res)
                    return
                }
                enFond(res) { installer(File(appel.argument<String>("chemin")!!)) }
            }
            "peutInstaller" -> res.success(packageManager.canRequestPackageInstalls())
            "demanderNotifications" -> {
                if (android.os.Build.VERSION.SDK_INT >= 33) {
                    requestPermissions(arrayOf(android.Manifest.permission.POST_NOTIFICATIONS), 7)
                }
                res.success(null)
            }
            "effetsAudio" -> {
                val actif = appel.argument<Boolean>("actif") == true
                val niveaux = appel.argument<List<Double>>("bandes") ?: emptyList()
                val forceBasses = (appel.argument<Number>("basses")?.toInt() ?: 0).coerceIn(0, 1000)
                val gainDb = (appel.argument<Number>("gain")?.toDouble() ?: 0.0).coerceIn(0.0, 15.0)
                try {
                    if (!actif && forceBasses == 0 && gainDb == 0.0) {
                        egaliseur?.enabled = false
                        basses?.enabled = false
                        amplificateur?.enabled = false
                    } else {
                        if (egaliseur == null) egaliseur = Equalizer(0, 0)
                        egaliseur?.let { eq ->
                            eq.enabled = actif
                            if (actif && niveaux.isNotEmpty()) {
                                val min = eq.bandLevelRange[0].toInt()
                                val max = eq.bandLevelRange[1].toInt()
                                val nb = eq.numberOfBands.toInt()
                                for (i in 0 until minOf(nb, niveaux.size)) {
                                    val c = (niveaux[i].coerceIn(-1.0, 1.0) * (max - min) / 2.0 + (max + min) / 2.0)
                                        .toInt().coerceIn(min, max).toShort()
                                    eq.setBandLevel(i.toShort(), c)
                                }
                            }
                        }
                        if (forceBasses > 0) {
                            if (basses == null) basses = BassBoost(0, 0)
                            basses?.enabled = true
                            basses?.setStrength(forceBasses.toShort())
                        } else {
                            basses?.enabled = false
                        }
                        if (gainDb > 0.0) {
                            if (amplificateur == null) amplificateur = LoudnessEnhancer(0)
                            amplificateur?.enabled = true
                            amplificateur?.setTargetGain((gainDb * 100).toInt())
                        } else {
                            amplificateur?.enabled = false
                        }
                    }
                    res.success(true)
                } catch (e: Throwable) {
                    res.success(false)
                }
            }
            else -> res.notImplemented()
        }
    }

    /** Installe l'APK via PackageInstaller : sans confirmation quand Android l'autorise (12+, mises à jour suivantes). */
    private fun installer(apk: File): Boolean {
        val pi = packageManager.packageInstaller
        val params = PackageInstaller.SessionParams(PackageInstaller.SessionParams.MODE_FULL_INSTALL)
        if (android.os.Build.VERSION.SDK_INT >= 31) {
            params.setRequireUserAction(PackageInstaller.SessionParams.USER_ACTION_NOT_REQUIRED)
        }
        val id = pi.createSession(params)
        pi.openSession(id).use { session ->
            apk.inputStream().use { entree ->
                session.openWrite("yt-nexus", 0, apk.length()).use { sortie ->
                    entree.copyTo(sortie)
                    session.fsync(sortie)
                }
            }
            val retour = PendingIntent.getBroadcast(
                this, id, Intent(this, RecepteurInstallation::class.java).setPackage(packageName),
                PendingIntent.FLAG_MUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
            )
            session.commit(retour.intentSender)
        }
        return true
    }

    private fun lancer(i: Intent, res: MethodChannel.Result) {
        try {
            startActivity(i)
            res.success(true)
        } catch (e: Exception) {
            res.error("erreur", "Aucune application pour ouvrir ce fichier", null)
        }
    }

    private fun demarrerMoteur() {
        YoutubeDL.getInstance().init(applicationContext)
        FFmpeg.getInstance().init(applicationContext)
    }

    private fun initialiser(): Map<String, Any?> {
        if (!pret) {
            try {
                demarrerMoteur()
            } catch (e: Throwable) {
                // Moteur extrait à moitié (app tuée pendant le 1er lancement, mise à jour ratée…) :
                // on efface Python/ffmpeg/yt-dlp extraits et on recommence, sans que
                // l'utilisateur ait à vider le cache lui-même.
                File(noBackupFilesDir, "youtubedl-android").deleteRecursively()
                demarrerMoteur()
            }
            pret = true
        }
        return mapOf(
            "version" to YoutubeDL.getInstance().versionName(applicationContext),
            "versionApp" to packageManager.getPackageInfo(packageName, 0).versionName,
            "abi" to (android.os.Build.SUPPORTED_ABIS.firstOrNull() ?: ""),
            "fichiers" to filesDir.absolutePath,
            "cache" to cacheDir.absolutePath,
            "travail" to (getExternalFilesDir("travail") ?: File(filesDir, "travail")).absolutePath,
        )
    }

    /** Lance yt-dlp. Avec `flux`, chaque ligne (stdout + stderr) part en événement. */
    private fun executer(appel: MethodCall, res: MethodChannel.Result) {
        val id = appel.argument<String>("id")!!
        val args = appel.argument<List<String>>("args")!!
        val flux = appel.argument<Boolean>("flux") == true
        pool.execute {
            val requete = YoutubeDLRequest(emptyList<String>()).addCommands(args)
            try {
                val r = if (flux) {
                    YoutubeDL.getInstance().execute(requete, id, true) { _, _, ligne ->
                        emettre(mapOf("type" to "ligne", "id" to id, "ligne" to ligne))
                    }
                } else {
                    YoutubeDL.getInstance().execute(requete, id, false, null)
                }
                repondre(res, mapOf("code" to r.exitCode, "sortie" to r.out, "erreur" to r.err))
            } catch (e: YoutubeDL.CanceledException) {
                repondre(res, mapOf("code" to -1, "annule" to true, "sortie" to "", "erreur" to ""))
            } catch (e: YoutubeDLException) {
                repondre(res, mapOf("code" to 1, "sortie" to "", "erreur" to (e.message ?: "")))
            } catch (e: Throwable) {
                repondre(res, mapOf("code" to 1, "sortie" to "", "erreur" to (e.message ?: e.toString())))
            }
        }
    }

    private fun estTemporaire(f: File): Boolean {
        val n = f.name
        return n.endsWith(".part") || n.endsWith(".ytdl") || n.contains(".temp.") || n.contains("-Frag") ||
            Regex("""\.f[\w-]+\.\w+$""").containsMatchIn(n)
    }

    /** Déplace les fichiers finis du dossier de travail vers Téléchargements/YT-NEXUS. */
    private fun publier(dossier: File, sousDossier: String): List<Map<String, Any?>> {
        val resultats = mutableListOf<Map<String, Any?>>()
        if (!dossier.exists()) return resultats
        val base = (Environment.DIRECTORY_DOWNLOADS + "/YT-NEXUS/" + sousDossier).trimEnd('/')
        dossier.walkTopDown().filter { it.isFile && !estTemporaire(it) }.forEach { f ->
            if (StatFs(Environment.getExternalStorageDirectory().absolutePath).availableBytes < f.length() + 10L * 1024 * 1024) {
                throw Exception("Espace insuffisant dans Téléchargements : libère de la place puis réessaie.")
            }
            val relatif = f.parentFile!!.relativeTo(dossier).path
            val chemin = if (relatif.isEmpty()) base else "$base/$relatif"
            val ext = f.extension.lowercase()
            val mime = MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext) ?: when (ext) {
                "mkv" -> "video/x-matroska"
                "opus" -> "audio/ogg"
                "m4a" -> "audio/mp4"
                "mp3" -> "audio/mpeg"
                "flac" -> "audio/flac"
                "wav" -> "audio/wav"
                "srt", "vtt", "lrc" -> "text/plain"
                else -> "application/octet-stream"
            }
            val valeurs = ContentValues().apply {
                put(MediaStore.MediaColumns.DISPLAY_NAME, f.name)
                put(MediaStore.MediaColumns.MIME_TYPE, mime)
                put(MediaStore.MediaColumns.RELATIVE_PATH, "$chemin/")
                put(MediaStore.MediaColumns.IS_PENDING, 1)
            }
            val uri = contentResolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, valeurs)
                ?: throw Exception("Impossible de créer ${f.name} dans Téléchargements")
            try {
                contentResolver.openOutputStream(uri)!!.use { sortie -> f.inputStream().use { it.copyTo(sortie) } }
            } catch (e: Exception) {
                // Une copie interrompue ne doit pas laisser un fichier incomplet dans MediaStore.
                contentResolver.delete(uri, null, null)
                throw e
            }
            valeurs.clear()
            valeurs.put(MediaStore.MediaColumns.IS_PENDING, 0)
            contentResolver.update(uri, valeurs, null, null)
            // Le nom peut avoir été changé par Android en cas de doublon
            var nom = f.name
            contentResolver.query(uri, arrayOf(MediaStore.MediaColumns.DISPLAY_NAME), null, null, null)?.use {
                if (it.moveToFirst()) nom = it.getString(0)
            }
            resultats.add(
                mapOf(
                    "nom" to nom, "uri" to uri.toString(), "chemin" to "$chemin/$nom",
                    "taille" to f.length(), "mime" to mime,
                )
            )
            f.delete()
        }
        dossier.deleteRecursively()
        return resultats
    }

    private fun existe(uri: Uri): Boolean = try {
        contentResolver.query(uri, arrayOf(MediaStore.MediaColumns._ID), null, null, null)?.use { it.count > 0 } ?: false
    } catch (e: Exception) {
        false
    }

    private fun nettoyerNomFichier(nom: String): String {
        val propre = nom.replace(Regex("""[/\\:*?"<>|\x00-\x1F]+"""), " ").replace(Regex("""\s+"""), " ").trim().trim('.')
        return if (propre.isEmpty()) "media" else if (propre.length > 140) propre.substring(0, 140).trim() else propre
    }

    private fun renommerFichier(uri: Uri, nouveauNom: String): Map<String, Any?>? {
        return try {
            var nomActuel = ""
            var relActuel = Environment.DIRECTORY_DOWNLOADS + "/YT-NEXUS/"
            contentResolver.query(
                uri,
                arrayOf(MediaStore.MediaColumns.DISPLAY_NAME, MediaStore.MediaColumns.RELATIVE_PATH),
                null,
                null,
                null,
            )?.use { c ->
                if (c.moveToFirst()) {
                    nomActuel = c.getString(0) ?: ""
                    relActuel = c.getString(1) ?: relActuel
                }
            }
            val point = nomActuel.lastIndexOf('.')
            val ext = if (point > 0 && point < nomActuel.length - 1) nomActuel.substring(point) else ""
            val propre = nettoyerNomFichier(nouveauNom)
            val nomCible = if (ext.isNotEmpty() && !propre.lowercase().endsWith(ext.lowercase())) "$propre$ext" else propre
            val vals = ContentValues().apply { put(MediaStore.MediaColumns.DISPLAY_NAME, nomCible) }
            if (contentResolver.update(uri, vals, null, null) <= 0) return null
            var nomFinal = nomCible
            contentResolver.query(uri, arrayOf(MediaStore.MediaColumns.DISPLAY_NAME), null, null, null)?.use { c ->
                if (c.moveToFirst()) nomFinal = c.getString(0) ?: nomCible
            }
            mapOf("nom" to nomFinal, "chemin" to "${relActuel.trimEnd('/')}/$nomFinal")
        } catch (_: Throwable) {
            null
        }
    }

    private fun listerFichiersMediaStore(): List<Map<String, Any?>> {
        val out = mutableListOf<Map<String, Any?>>()
        try {
            val cols = arrayOf(
                MediaStore.MediaColumns._ID,
                MediaStore.MediaColumns.DISPLAY_NAME,
                MediaStore.MediaColumns.RELATIVE_PATH,
                MediaStore.MediaColumns.MIME_TYPE,
                MediaStore.MediaColumns.SIZE,
            )
            contentResolver.query(
                MediaStore.Downloads.EXTERNAL_CONTENT_URI,
                cols,
                "${MediaStore.MediaColumns.RELATIVE_PATH} LIKE ? AND ${MediaStore.MediaColumns.IS_PENDING} = 0",
                arrayOf("${Environment.DIRECTORY_DOWNLOADS}/YT-NEXUS%"),
                "${MediaStore.MediaColumns.DATE_MODIFIED} DESC",
            )?.use { c ->
                while (c.moveToNext()) {
                    val id = c.getLong(0)
                    val nom = c.getString(1) ?: continue
                    val rel = (c.getString(2) ?: "").trimEnd('/')
                    val mime = c.getString(3) ?: "*/*"
                    val taille = c.getLong(4)
                    val uri = ContentUris.withAppendedId(MediaStore.Downloads.EXTERNAL_CONTENT_URI, id)
                    out.add(
                        mapOf(
                            "nom" to nom,
                            "uri" to uri.toString(),
                            "chemin" to if (rel.isEmpty()) nom else "$rel/$nom",
                            "mime" to mime,
                            "taille" to taille,
                        )
                    )
                }
            }
        } catch (_: Throwable) {
        }
        return out
    }

    private fun extraireAudio(uri: Uri, titre: String, formatRaw: String): Map<String, Any?> {
        if (!pret) initialiser()
        val format = if (formatRaw.lowercase() == "m4a") "m4a" else "mp3"
        val ffmpegBin = File(applicationInfo.nativeLibraryDir, "libffmpeg.so")
        if (!ffmpegBin.exists()) throw Exception("FFmpeg embarqué introuvable.")

        val tmpRoot = File(getExternalFilesDir("travail") ?: File(filesDir, "travail"), "extract_${UUID.randomUUID()}")
        tmpRoot.mkdirs()
        try {
            var nomSource = "source.mp4"
            var tailleSource = 0L
            contentResolver.query(uri, arrayOf(MediaStore.MediaColumns.DISPLAY_NAME, MediaStore.MediaColumns.SIZE), null, null, null)?.use { c ->
                if (c.moveToFirst()) {
                    nomSource = c.getString(0) ?: nomSource
                    tailleSource = c.getLong(1)
                }
            }
            val libre = StatFs(tmpRoot.absolutePath).availableBytes
            if (tailleSource > 0 && libre < tailleSource + 20L * 1024 * 1024) {
                throw Exception("Espace insuffisant pour extraire l'audio.")
            }

            val dot = nomSource.lastIndexOf('.')
            val extSrc = if (dot > 0 && dot < nomSource.length - 1) nomSource.substring(dot) else ".mp4"
            val srcFile = File(tmpRoot, "input$extSrc")
            contentResolver.openInputStream(uri)?.use { entree ->
                srcFile.outputStream().use { sortie -> entree.copyTo(sortie) }
            } ?: throw Exception("Impossible de lire la vidéo source.")

            val stem = nettoyerNomFichier(titre)
            val outDir = File(tmpRoot, "out").apply { mkdirs() }
            val outFile = File(outDir, "$stem.$format")

            val cmd = mutableListOf(
                ffmpegBin.absolutePath,
                "-y",
                "-i", srcFile.absolutePath,
                "-vn",
                "-sn",
                "-dn",
                "-map_metadata", "0",
            )
            if (format == "m4a") {
                cmd.addAll(listOf("-c:a", "aac", "-b:a", "192k", "-movflags", "+faststart"))
            } else {
                cmd.addAll(listOf("-c:a", "libmp3lame", "-q:a", "2"))
            }
            cmd.add(outFile.absolutePath)

            val packages = File(File(noBackupFilesDir, "youtubedl-android"), "packages")
            val ldPaths = listOf(
                File(packages, "python/usr/lib").absolutePath,
                File(packages, "ffmpeg/usr/lib").absolutePath,
                File(packages, "aria2c/usr/lib").absolutePath,
            ).joinToString(":")

            val pb = ProcessBuilder(cmd).redirectErrorStream(true)
            val env = pb.environment()
            val prevLd = env["LD_LIBRARY_PATH"]
            env["LD_LIBRARY_PATH"] = if (prevLd.isNullOrEmpty()) ldPaths else "$ldPaths:$prevLd"

            val proc = pb.start()
            val dernieres = ArrayDeque<String>(24)
            BufferedReader(InputStreamReader(proc.inputStream)).use { br ->
                var l = br.readLine()
                while (l != null) {
                    if (dernieres.size >= 24) dernieres.removeFirst()
                    dernieres.addLast(l)
                    l = br.readLine()
                }
            }
            val code = proc.waitFor()
            if (code != 0 || !outFile.exists() || outFile.length() == 0L) {
                val msg = dernieres.takeLast(5).joinToString(" | ")
                throw Exception(if (msg.isNotEmpty()) "Échec extraction audio : $msg" else "Cette vidéo ne contient pas de piste audio exploitable.")
            }

            return publier(outDir, "Audio extrait").firstOrNull()
                ?: throw Exception("Impossible d'enregistrer le fichier audio extrait.")
        } finally {
            tmpRoot.deleteRecursively()
        }
    }
}
