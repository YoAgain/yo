package app.justyo.android

import android.content.Context
import android.content.Intent
import android.graphics.BitmapFactory
import android.text.format.DateUtils
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.OpenInNew
import androidx.compose.material.icons.filled.CheckCircle
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.core.content.edit
import androidx.core.net.toUri
import java.io.ByteArrayOutputStream
import java.io.File
import java.security.MessageDigest
import java.util.Locale
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import okhttp3.OkHttpClient
import okhttp3.Request
import org.json.JSONArray
import org.json.JSONObject
import uniffi.yo.*

/**
 * Settings › Services: the Yo Services catalog (api.justyo.app/services) and the services this account is connected
 * with (IFTTT…), since when, and Disconnect. A bot tapped is asked about on the list ("Add & Yo").
 * The core keeps the connections (synced, the same on every device); Disconnect is its disconnect: the service is told,
 * end-to-end encrypted, and forgets this account.
 */
internal data class ConnectedService(val user: String, val name: String, val phase: Phase, val sinceMs: Long?) {
    enum class Phase { CONNECTED, CONNECTING, DISCONNECTING }
}

/** Connected, on the way there, or on the way out; refused or ended ones are not shown. `sinceMs` 0: not said. */
internal fun connectedService(c: YoConnection, sinceMs: ULong): ConnectedService? {
    val phase = when {
        c.ending -> ConnectedService.Phase.DISCONNECTING
        c.connected -> ConnectedService.Phase.CONNECTED
        c.waiting -> ConnectedService.Phase.CONNECTING
        else -> return null
    }
    val since = sinceMs.toLong().takeIf { phase == ConnectedService.Phase.CONNECTED && it > 0 }
    return ConnectedService(c.user, c.name, phase, since)
}

internal data class ServiceEntry(
    val name: String,
    val about: String = "",
    /** Connects Yo with another service; else a bot to Yo. */
    val bridge: Boolean,
    val help: String? = null,
    val logo: String? = null,
) {
    val isTest: Boolean
        get() = name.lowercase() == "pingtest" || about.lowercase().contains("(for tests)")

    /** Its picture: only one of the catalog's own host, by the path the server gives. */
    val logoUrl: String? get() = logo?.takeIf(LogoPath::matches)?.let { ServiceCatalog.API_BASE + it }

    /** Where connecting it begins, in the browser: the catalog's address if it is one of a partner's known here, else
     *  justyo.co's own page for the service. */
    val connectUrl: String
        get() = help?.takeIf { PartnerPage.matchEntire(it)?.groupValues?.get(1) in Partners }
            ?: "https://justyo.co/p/services/${name.lowercase()}"
}

/** A bridge's row: of the catalog, of the account's connections, or both. */
internal data class BridgeServiceItem(val entry: ServiceEntry, val connection: ConnectedService?)

/** Whose pages the app opens from the catalog; a new partner's until then by way of justyo.co. */
private val Partners = setOf("justyo.co", "ifttt.com", "ifttt.ai")
private val PartnerPage = Regex("https://([a-z0-9.-]+)/[A-Za-z0-9._/-]*")
internal const val MAX_SERVICES = 40
internal const val MAX_ABOUT = 80
private val LogoPath = Regex("/services/[A-Za-z0-9._-]{1,64}\\.png(\\?v=[A-Za-z0-9]{1,64})?")
private val ServiceName = Regex("[A-Za-z0-9._]{1,32}")

/**
 * The entries the app can show; null for no catalog at all, or one with nothing in it: the one before stays then. An
 * entry that does not read is left out, the others stay. A bot is only what says so (`"bridge": null`): an entry of a
 * later kind is never offered as one. As iOS's ServiceCatalog.swift.
 */
internal fun parseServicesCatalog(raw: String, includeTests: Boolean = BuildConfig.DEBUG): List<ServiceEntry>? = runCatching {
    val array = JSONArray(raw)
    val seen = HashSet<String>()
    val out = ArrayList<ServiceEntry>()
    for (i in 0 until array.length()) {
        if (out.size == MAX_SERVICES) break
        val obj = array.optJSONObject(i) ?: continue
        val name = (obj.opt("name") as? String)?.takeIf(ServiceName::matches) ?: continue
        val bridge = obj.optJSONObject("bridge")
        if (bridge == null && obj.opt("bridge") != JSONObject.NULL) continue
        val entry = ServiceEntry(name, brief(obj.opt("about") as? String ?: ""), bridge != null,
            help = bridge?.opt("help_url") as? String, logo = obj.opt("logo") as? String)
        if ((includeTests || !entry.isTest) && seen.add(name.lowercase())) out.add(entry)
    }
    out.takeIf { it.isNotEmpty() }
}.getOrNull()

/** One short line: no line breaks, control or direction characters. */
internal fun brief(text: String): String {
    val plain = StringBuilder()
    text.codePoints().forEachOrdered { point ->
        when (Character.getType(point).toByte()) {
            Character.CONTROL, Character.FORMAT, Character.LINE_SEPARATOR, Character.PARAGRAPH_SEPARATOR,
            Character.PRIVATE_USE, Character.UNASSIGNED, Character.SURROGATE -> plain.append(' ')
            else -> plain.appendCodePoint(point)
        }
    }
    val line = plain.split(Regex("\\s+")).filter { it.isNotEmpty() }.joinToString(" ")
    if (line.codePointCount(0, line.length) <= MAX_ABOUT) return line
    return line.substring(0, line.offsetByCodePoints(0, MAX_ABOUT - 1)) + "…"
}

/** The catalog's bridges, each with its connection, then every connection the catalog does not name (no catalog here
 *  yet, or a service taken out of it): what is connected can always be disconnected. */
internal fun bridgeItems(catalog: List<ServiceEntry>, connections: List<ConnectedService>): List<BridgeServiceItem> {
    val left = connections.toMutableList()
    val items = catalog.filter { it.bridge }.map { entry ->
        val at = left.indexOfFirst { it.name.equals(entry.name, ignoreCase = true) }
        BridgeServiceItem(entry, if (at < 0) null else left.removeAt(at))
    }
    return items + left.map { BridgeServiceItem(ServiceEntry(it.name, bridge = true), it) }
}

/** Direct, outside OHTTP (YoIP 4.1): so it says nothing of who asks. The same for everybody: no account, no cookie, and
 *  no version or language; the same as iOS sends. */
internal fun serviceRequest(url: String): Request =
    Request.Builder().url(url).header("User-Agent", "Yo").header("Accept-Language", "en").build()

/** As long as the server says it holds (an hour), the catalog is not asked for again, however often the page opens. */
internal fun catalogFresh(at: Long, now: Long) = now - at in 0 until 3_600_000

/** Asked only while Settings › Services is open, at most once an hour; the catalog and its pictures stay on the phone. */
internal object ServiceCatalog {
    const val API_BASE = "https://api.justyo.app"
    private const val ENDPOINT = "$API_BASE/services"
    private const val PREFS = "services_catalog"
    private const val CACHE_KEY = "catalog_v1"
    private const val TIME_KEY = "catalog_at"
    private const val MAX_CATALOG_BYTES = 256 * 1024
    private const val MAX_LOGO_BYTES = 512 * 1024

    private val client: OkHttpClient by lazy {
        OkHttpClient.Builder()
            .callTimeout(12, TimeUnit.SECONDS)
            .connectTimeout(10, TimeUnit.SECONDS)
            .readTimeout(12, TimeUnit.SECONDS)
            .followRedirects(false)
            .followSslRedirects(false)
            .build()
    }

    @Volatile private var memoryCache: List<ServiceEntry>? = null
    private val logos = ConcurrentHashMap<String, ImageBitmap>()

    fun cached(context: Context, includeTests: Boolean = BuildConfig.DEBUG): List<ServiceEntry>? {
        memoryCache?.let { return it }
        val raw = context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE).getString(CACHE_KEY, null)
            ?: return null
        return parseServicesCatalog(raw, includeTests)?.also { memoryCache = it }
    }

    fun isFresh(context: Context) = catalogFresh(
        context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE).getLong(TIME_KEY, 0), System.currentTimeMillis())

    fun fetch(context: Context, includeTests: Boolean = BuildConfig.DEBUG): List<ServiceEntry>? {
        val bytes = fetchBytes(ENDPOINT, MAX_CATALOG_BYTES) ?: return null
        val raw = bytes.toString(Charsets.UTF_8)
        val parsed = parseServicesCatalog(raw, includeTests) ?: return null
        memoryCache = parsed
        context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit {
            putString(CACHE_KEY, raw)
            putLong(TIME_KEY, System.currentTimeMillis())
        }
        return parsed
    }

    fun cachedLogo(url: String): ImageBitmap? = logos[url]

    /** A service's picture, small; kept once it reads as one. */
    fun loadLogo(context: Context, url: String): ImageBitmap? {
        logos[url]?.let { return it }
        val dir = File(context.applicationContext.cacheDir, "service-logos")
        val file = File(dir, sha256Hex(url))
        val kept = if (file.isFile && file.length() in 1..MAX_LOGO_BYTES) runCatching { picture(file.readBytes()) }.getOrNull() else null
        val bitmap = kept ?: fetchBytes(url, MAX_LOGO_BYTES)?.let { bytes ->
            picture(bytes)?.also { runCatching { dir.mkdirs(); file.writeBytes(bytes) } }
        } ?: return null
        logos[url] = bitmap
        return bitmap
    }

    private fun picture(bytes: ByteArray): ImageBitmap? {
        val options = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeByteArray(bytes, 0, bytes.size, options)
        val side = maxOf(options.outWidth, options.outHeight)
        if (side !in 1..2048) return null
        options.inJustDecodeBounds = false
        options.inSampleSize = Integer.highestOneBit(maxOf(1, side / 144))
        return BitmapFactory.decodeByteArray(bytes, 0, bytes.size, options)?.asImageBitmap()
    }

    private fun fetchBytes(url: String, maxBytes: Int): ByteArray? = runCatching {
        client.newCall(serviceRequest(url)).execute().use { response ->
            if (response.code != 200) return@use null
            val body = response.body
            if (body.contentLength() > maxBytes) return@use null
            body.byteStream().use { stream ->
                val out = ByteArrayOutputStream()
                val buf = ByteArray(4096)
                while (true) {
                    val n = stream.read(buf)
                    if (n < 0) break
                    if (out.size() + n > maxBytes) return@use null
                    out.write(buf, 0, n)
                }
                out.toByteArray()
            }
        }
    }.getOrNull()

    private fun sha256Hex(text: String): String =
        MessageDigest.getInstance("SHA-256").digest(text.toByteArray(Charsets.UTF_8))
            .joinToString("") { "%02x".format(Locale.ROOT, it) }
}

private fun openServiceUrl(context: Context, url: String) {
    runCatching {
        context.startActivity(Intent(Intent.ACTION_VIEW, url.toUri()).addCategory(Intent.CATEGORY_BROWSABLE))
    }
}

@Composable internal fun ServicesPage(repo: Repository, friends: List<Friend>, onClose: () -> Unit) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    // Again when a service answered (connected, ended), or another device of the account changed one.
    val changed by remember { repo.state.map { it.connectionsChanged }.distinctUntilChanged() }.collectAsState(0)
    var catalog by remember { mutableStateOf(ServiceCatalog.cached(context).orEmpty()) }
    var loading by remember { mutableStateOf(catalog.isEmpty()) }
    var retryTick by remember { mutableIntStateOf(0) }
    // null until read: no row says "Connect" for what may be connected.
    var connections by remember { mutableStateOf<List<ConnectedService>?>(null) }
    var leaving by remember { mutableStateOf<ConnectedService?>(null) }
    // The page outside Yo a bridge is connected on, asked about first.
    var opening by remember { mutableStateOf<String?>(null) }
    var busy by remember { mutableStateOf(false) }
    // A bot tapped: a second tap while the page closes asks nothing more.
    var picked by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }

    suspend fun loadConnections() {
        withContext(Dispatchers.IO) { runCatching { repo.connectedServices() }.getOrNull() }?.let { connections = it }
    }

    // Again while one is connecting: a connect nobody answers runs out by itself, without an event.
    LaunchedEffect(changed) {
        loadConnections()
        while (connections?.any { it.phase == ConnectedService.Phase.CONNECTING } ?: true) {
            delay(if (connections == null) 2_000L else 30_000L)
            loadConnections()
        }
    }
    LaunchedEffect(retryTick) {
        if (catalog.isNotEmpty() && ServiceCatalog.isFresh(context)) return@LaunchedEffect
        loading = true
        withContext(Dispatchers.IO) { ServiceCatalog.fetch(context) }?.let { catalog = it } // else the one from before stays
        loading = false
    }

    val bridges = remember(catalog, connections) { bridgeItems(catalog, connections.orEmpty()) }
    val bots = remember(catalog) { catalog.filter { !it.bridge } }
    // Only a friend who is a bot counts, never a person with a name like it.
    val addedSkeletons = remember(friends) {
        friends.asSequence()
            .filter { it.bot && it.group == null && !it.gone && !it.blocked && !it.request }
            .map { usernameSkeleton(it.name) }
            .toSet()
    }

    if (bridges.isNotEmpty()) {
        Section(
            null,
            stringResource(R.string.services_footer),
            *bridges.map { item ->
                val connection = item.connection
                val status = connection?.let { service ->
                    when (service.phase) {
                        ConnectedService.Phase.CONNECTING -> stringResource(R.string.services_connecting)
                        ConnectedService.Phase.DISCONNECTING -> stringResource(R.string.services_disconnecting)
                        ConnectedService.Phase.CONNECTED -> service.sinceMs?.let {
                            stringResource(
                                R.string.services_connected_since,
                                DateUtils.formatDateTime(context, it, DateUtils.FORMAT_SHOW_DATE or DateUtils.FORMAT_ABBREV_MONTH or DateUtils.FORMAT_SHOW_YEAR),
                            )
                        } ?: stringResource(R.string.services_connected)
                    }
                }
                val supporting = status ?: aboutText(item.entry)
                if (connection != null) {
                    val leave = "${stringResource(R.string.services_disconnect)}, ${item.entry.name}"
                    Setting(
                        item.entry.name,
                        leading = { ServiceLogo(item.entry.name, item.entry.logoUrl, 36) },
                        supporting = supporting,
                        trailing = when (connection.phase) {
                            ConnectedService.Phase.CONNECTED -> { {
                                TextButton(onClick = { error = null; leaving = connection },
                                    modifier = Modifier.semantics { contentDescription = leave }) {
                                    Text(stringResource(R.string.services_disconnect), color = MaterialTheme.colorScheme.error)
                                }
                            } }
                            ConnectedService.Phase.CONNECTING, ConnectedService.Phase.DISCONNECTING -> null
                        },
                    )
                } else {
                    Setting(
                        item.entry.name,
                        leading = { ServiceLogo(item.entry.name, item.entry.logoUrl, 36) },
                        supporting = supporting,
                        trailing = if (connections == null) null else { {
                            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                                Text(
                                    stringResource(R.string.services_connect),
                                    color = MaterialTheme.colorScheme.primary,
                                    style = MaterialTheme.typography.labelLarge,
                                )
                                Icon(
                                    Icons.AutoMirrored.Filled.OpenInNew,
                                    null,
                                    Modifier.size(16.dp),
                                    tint = MaterialTheme.colorScheme.primary,
                                )
                            }
                        } },
                        onClick = { if (connections != null) opening = item.entry.connectUrl },
                    )
                }
            }.toTypedArray(),
        )
    }

    if (bots.isNotEmpty()) {
        Section(
            stringResource(R.string.services_bots),
            null,
            *bots.map { bot ->
                val added = usernameSkeleton(bot.name) in addedSkeletons
                Setting(
                    bot.name,
                    leading = { BotServiceIcon(bot.name, bot.logoUrl, 36) },
                    supporting = aboutText(bot),
                    trailing = if (added) { {
                        Icon(Icons.Default.CheckCircle, stringResource(R.string.services_added), Modifier.size(18.dp), tint = MaterialTheme.colorScheme.primary)
                    } } else { {
                        Text(
                            stringResource(R.string.md_add),
                            color = MaterialTheme.colorScheme.primary,
                            style = MaterialTheme.typography.labelLarge,
                        )
                    } },
                    // The list asks "Add & Yo" (or "Yo" for a friend): the tap here sends nothing.
                    onClick = {
                        if (!picked) {
                            picked = true
                            onClose()
                            repo.command { invite(bot.name) }
                        }
                    },
                )
            }.toTypedArray(),
        )
    }

    if (catalog.isEmpty() && loading) {
        Box(Modifier.fillMaxWidth().padding(vertical = 32.dp), contentAlignment = Alignment.Center) {
            CircularProgressIndicator()
        }
    } else if (catalog.isEmpty()) {
        Section(
            null,
            null,
            Setting(
                stringResource(R.string.settings_retry),
                supporting = stringResource(R.string.services_load_failed),
                onClick = { retryTick++ },
            ),
        )
    }

    opening?.let { url ->
        AlertDialog(
            onDismissRequest = { opening = null },
            title = { Text(stringResource(R.string.services_open_title, url.toUri().host.orEmpty())) },
            confirmButton = {
                TextButton(onClick = { opening = null; openServiceUrl(context, url) }) { Text(stringResource(R.string.services_open)) }
            },
            dismissButton = { TextButton(onClick = { opening = null }) { Text(stringResource(R.string.settings_cancel)) } },
        )
    }

    leaving?.let { service ->
        AlertDialog(
            onDismissRequest = { if (!busy) leaving = null },
            title = { Text(stringResource(R.string.services_disconnect_title, service.name)) },
            text = {
                Column {
                    Text(stringResource(R.string.services_disconnect_message, service.name))
                    error?.let { Text(it, color = MaterialTheme.colorScheme.error) }
                }
            },
            confirmButton = {
                TextButton(
                    enabled = !busy,
                    onClick = {
                        busy = true
                        scope.launch {
                            val origin = repo.sessions.origin
                            try {
                                withContext(Dispatchers.IO) { repo.disconnectService(service.user) }
                                leaving = null
                                loadConnections()
                            } catch (e: CancellationException) {
                                throw e
                            } catch (e: Exception) {
                                repo.ifReplaced(e, origin)
                                loadConnections()
                                // Ended meanwhile, by another device or although the answer was lost: nothing to say.
                                if (connections?.none { it.user == service.user && it.phase == ConnectedService.Phase.CONNECTED } == true) leaving = null
                                else error = friendlyError(context, e)
                            } finally {
                                busy = false
                            }
                        }
                    },
                ) { Text(stringResource(R.string.services_disconnect), color = MaterialTheme.colorScheme.error) }
            },
            dismissButton = {
                TextButton(enabled = !busy, onClick = { leaving = null }) {
                    Text(stringResource(R.string.settings_cancel))
                }
            },
        )
    }
}

/** The catalog is in English: the texts known here in Settings' language, another as it came. */
@Composable private fun aboutText(entry: ServiceEntry): String? = when (entry.about) {
    "" -> null
    "Connects Yo with IFTTT." -> stringResource(R.string.services_about_ifttt)
    "Sends back what you send." -> stringResource(R.string.services_about_ping)
    "Thinks for a moment, then answers with a picture." -> stringResource(R.string.services_about_yogpt)
    else -> entry.about
}

@Composable private fun ServiceLogo(name: String, logoUrl: String?, diameter: Int) {
    val context = LocalContext.current
    val bitmap by produceState(logoUrl?.let(ServiceCatalog::cachedLogo), logoUrl) {
        if (logoUrl != null && value == null) {
            value = withContext(Dispatchers.IO) { ServiceCatalog.loadLogo(context, logoUrl) }
        }
    }
    val image = bitmap
    if (image != null) {
        Image(
            bitmap = image,
            contentDescription = null,
            contentScale = ContentScale.Crop,
            modifier = Modifier.size(diameter.dp).clip(RoundedCornerShape((diameter * 0.24f).dp)),
        )
    } else {
        SettingsAvatar(name, diameter)
    }
}

@Composable private fun BotServiceIcon(name: String, logoUrl: String?, diameter: Int) {
    Box(Modifier.size(diameter.dp)) {
        ServiceLogo(name, logoUrl, diameter)
        Box(
            Modifier
                .align(Alignment.BottomEnd)
                .size(16.dp)
                .background(MaterialTheme.colorScheme.surfaceBright, CircleShape)
                .padding(1.5.dp)
                .background(Amethyst, CircleShape),
            contentAlignment = Alignment.Center,
        ) {
            Text("/", style = TextStyle(fontFamily = YoFont, fontSize = 9.sp, color = Color.White))
        }
    }
}
