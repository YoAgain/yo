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
import java.io.File
import java.util.concurrent.ConcurrentHashMap
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import org.json.JSONArray
import org.json.JSONObject
import uniffi.oy.HttpTransport
import uniffi.yo.*

/**
 * Settings › Services: the hub's catalog of services and the ones this account is connected with (IFTTT…), since when,
 * and Disconnect. A bot tapped is asked about on the list ("Add & Yo").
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
    /** Not open to everyone yet (the other side still reviews it): shown only while connected, never offered. */
    val open: Boolean = true,
    val help: String? = null,
    val logo: String? = null,
) {
    val isTest: Boolean
        get() = name.lowercase() == "pingtest" || about.lowercase().contains("(for tests)")

    /** Its picture, by the path the hub has it at; null for any other path. */
    val logoPath: String? get() = logo?.takeIf(LogoPath::matches)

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
internal const val MAX_CATALOG = 256 * 1024
private val LogoPath = Regex("/services/[A-Za-z0-9_-]{1,64}\\.png(\\?v=[A-Za-z0-9]{1,64})?")
private val ServiceName = Regex("[A-Za-z0-9._]{1,32}")

/**
 * The entries the app can show; null for no catalog at all, or one with nothing in it: the one before stays then. An
 * entry that does not read is left out, the others stay. A bot is only what says so (`"bridge": null`): an entry of a
 * later kind is never offered as one. As iOS's ServiceCatalog.swift.
 */
internal fun parseServicesCatalog(raw: String, includeTests: Boolean = BuildConfig.DEBUG): List<ServiceEntry>? = runCatching {
    require(raw.length <= MAX_CATALOG)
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
            open = bridge == null || !bridge.has("open") || bridge.opt("open") == true,
            help = bridge?.opt("help_url") as? String, logo = obj.opt("logo") as? String)
        if ((includeTests || !entry.isTest) && seen.add(name.lowercase())) out.add(entry)
    }
    out.takeIf { it.isNotEmpty() }
}.getOrNull()

/** The hub's answer: its entries, or none. [failed]: it could not be asked, or its answer does not read. A hub from before
 *  the catalog (404), or with an empty one, is neither: nothing is wrong, there is no list, or the one from before. */
internal class CatalogAnswer(val raw: String?, val entries: List<ServiceEntry>?, val failed: Boolean)

internal fun catalogAnswer(includeTests: Boolean, ask: () -> ByteArray): CatalogAnswer {
    val raw = try { ask().toString(Charsets.UTF_8) } catch (e: Exception) {
        return CatalogAnswer(null, null, failed = (e as? YoException.Refused)?.status?.toInt() != 404)
    }
    val entries = parseServicesCatalog(raw, includeTests)
    val none = entries == null && runCatching { JSONArray(raw).length() == 0 }.getOrDefault(false)
    return CatalogAnswer(raw, entries, failed = entries == null && !none)
}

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

/** The catalog's bridges that are open or connected, each with its connection, then every connection the catalog does
 *  not name (no catalog here yet, or a service taken out of it): what is connected can always be disconnected. */
internal fun bridgeItems(catalog: List<ServiceEntry>, connections: List<ConnectedService>): List<BridgeServiceItem> {
    val left = connections.toMutableList()
    val items = catalog.filter { it.bridge }.mapNotNull { entry ->
        val at = left.indexOfFirst { it.name.equals(entry.name, ignoreCase = true) }
        if (at < 0 && !entry.open) null else BridgeServiceItem(entry, if (at < 0) null else left.removeAt(at))
    }
    return items + left.map { BridgeServiceItem(ServiceEntry(it.name, bridge = true), it) }
}

/** Within an hour the catalog is not asked for again, however often the page opens. */
internal fun catalogFresh(at: Long, now: Long) = now - at in 0 until 3_600_000

/** Asked only while Settings › Services is open, at most once an hour, and like all else inside OHTTP, naming no account;
 *  the catalog and its pictures stay on the phone. A hub that has none (from before it) leaves what is here. */
internal object ServiceCatalog {
    private const val PREFS = "services_catalog"
    private const val CACHE_KEY = "catalog_v1"
    private const val TIME_KEY = "catalog_at"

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

    fun fetch(context: Context, transport: HttpTransport, includeTests: Boolean = BuildConfig.DEBUG): CatalogAnswer {
        val answer = catalogAnswer(includeTests) { servicesCatalog(transport) }
        if (answer.entries != null) {
            memoryCache = answer.entries
            context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit {
                putString(CACHE_KEY, answer.raw)
                putLong(TIME_KEY, System.currentTimeMillis())
            }
        }
        return answer
    }

    fun cachedLogo(path: String): ImageBitmap? = logos[path]

    /** A service's picture, small; kept once it reads as one. */
    fun loadLogo(context: Context, transport: HttpTransport, path: String): ImageBitmap? {
        logos[path]?.let { return it }
        val dir = File(context.applicationContext.cacheDir, "service-logos")
        val file = File(dir, path.removePrefix("/services/").replace("?v=", "-"))
        val kept = if (file.isFile) runCatching { picture(file.readBytes()) }.getOrNull() else null
        val bitmap = kept ?: runCatching { serviceLogo(transport, path) }.getOrNull()?.let { bytes ->
            picture(bytes)?.also { runCatching { dir.mkdirs(); file.writeBytes(bytes) } }
        } ?: return null
        logos[path] = bitmap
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
    var failed by remember { mutableStateOf(false) }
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
        val answer = withContext(Dispatchers.IO) { ServiceCatalog.fetch(context, repo.transport) }
        answer.entries?.let { catalog = it } // else the one from before stays
        failed = answer.failed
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
                        leading = { ServiceLogo(repo.transport, item.entry.name, item.entry.logoPath, 36) },
                        supporting = supporting,
                        centered = true,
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
                        leading = { ServiceLogo(repo.transport, item.entry.name, item.entry.logoPath, 36) },
                        supporting = supporting,
                        centered = true,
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
                    leading = { BotServiceIcon(repo.transport, bot.name, bot.logoPath, 36) },
                    supporting = aboutText(bot),
                    centered = true,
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
    } else if (catalog.isEmpty() && failed) {
        Section(
            null,
            null,
            Setting(
                stringResource(R.string.settings_retry),
                supporting = stringResource(R.string.services_load_failed),
                onClick = { retryTick++ },
            ),
        )
    } else if (!loading && connections != null && bridges.isEmpty() && bots.isEmpty()) Note(stringResource(R.string.services_none))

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

@Composable private fun ServiceLogo(transport: HttpTransport, name: String, logoPath: String?, diameter: Int) {
    val context = LocalContext.current
    val bitmap by produceState(logoPath?.let(ServiceCatalog::cachedLogo), logoPath) {
        if (logoPath != null && value == null) {
            value = withContext(Dispatchers.IO) { ServiceCatalog.loadLogo(context, transport, logoPath) }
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

@Composable private fun BotServiceIcon(transport: HttpTransport, name: String, logoPath: String?, diameter: Int) {
    Box(Modifier.size(diameter.dp)) {
        ServiceLogo(transport, name, logoPath, diameter)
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
