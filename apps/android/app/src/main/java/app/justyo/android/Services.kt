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
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.core.content.edit
import androidx.core.net.toUri
import java.io.ByteArrayOutputStream
import java.io.File
import java.net.URI
import java.net.URLEncoder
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
import uniffi.yo.*

/**
 * Settings › Services: the Yo Services catalog (api.justyo.app/services) and the services this account is connected
 * with (IFTTT…), since when, and Disconnect. Bots (bridge == null) can be tapped to add and Yo right away.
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

internal data class ServiceBridge(val helpUrl: String?, val returnUrl: String?)

internal data class ServiceEntry(
    val name: String,
    val group: String?,
    val about: String,
    val bridge: ServiceBridge?,
    val logo: String?,
) {
    val isBridge: Boolean get() = bridge != null

    val isTest: Boolean
        get() = name.lowercase() == "pingtest" || about.lowercase().contains("(for tests)")

    /** Logo image URL on api.justyo.app, only when relative ("/…") and safe. */
    val logoUrl: String?
        get() {
            val path = logo?.takeIf { it.startsWith("/") && !it.startsWith("//") } ?: return null
            val full = ServiceCatalog.API_BASE + path
            val uri = runCatching { URI(full) }.getOrNull() ?: return null
            return full.takeIf {
                uri.scheme?.equals("https", ignoreCase = true) == true &&
                    uri.host?.equals("api.justyo.app", ignoreCase = true) == true
            }
        }

    /** Where connecting this bridge begins: its `help_url` if safe HTTPS, else justyo.co's page for it. */
    val connectUrl: String
        get() = safeHttpsUrl(bridge?.helpUrl) ?: run {
            val slug = URLEncoder.encode(name.lowercase(), "UTF-8").replace("+", "%20")
            "https://justyo.co/p/services/$slug"
        }
}

internal data class BridgeServiceItem(val entry: ServiceEntry, val connection: ConnectedService?)

internal fun safeHttpsUrl(raw: String?): String? {
    if (raw.isNullOrBlank()) return null
    val uri = runCatching { URI(raw) }.getOrNull() ?: return null
    return raw.takeIf { uri.scheme?.equals("https", ignoreCase = true) == true && !uri.host.isNullOrBlank() }
}

internal fun parseServicesCatalog(raw: String, includeTests: Boolean = BuildConfig.DEBUG): List<ServiceEntry>? =
    runCatching {
        val array = JSONArray(raw)
        val out = ArrayList<ServiceEntry>(array.length())
        for (i in 0 until array.length()) {
            val obj = array.getJSONObject(i)
            val name = obj.stringOrNull("name") ?: continue
            val group = obj.stringOrNull("group")
            val about = obj.stringOrNull("about").orEmpty()
            val logo = obj.stringOrNull("logo")
            val bridge = obj.optJSONObject("bridge")?.let { b ->
                ServiceBridge(b.stringOrNull("help_url"), b.stringOrNull("return_url"))
            }
            val entry = ServiceEntry(name = name, group = group, about = about, bridge = bridge, logo = logo)
            if (includeTests || !entry.isTest) out.add(entry)
        }
        out
    }.getOrNull()

/** Connectable services from the catalog paired with live connections, plus any connected service missing from
 *  the catalog (offline without cache, or a removed service). */
internal fun bridgeItems(catalog: List<ServiceEntry>, connections: List<ConnectedService>): List<BridgeServiceItem> {
    val byName = LinkedHashMap<String, ConnectedService>(connections.size)
    for (c in connections) byName.putIfAbsent(c.name.lowercase(), c)
    val seen = HashSet<String>()
    val items = ArrayList<BridgeServiceItem>()
    for (entry in catalog) {
        if (!entry.isBridge) continue
        val key = entry.name.lowercase()
        seen.add(key)
        items.add(BridgeServiceItem(entry, byName[key]))
    }
    for (connection in connections) {
        val key = connection.name.lowercase()
        if (!seen.add(key)) continue
        items.add(
            BridgeServiceItem(
                entry = ServiceEntry(connection.name, group = null, about = "", bridge = ServiceBridge(null, null), logo = null),
                connection = connection,
            ),
        )
    }
    return items
}

internal fun botItems(catalog: List<ServiceEntry>): List<ServiceEntry> = catalog.filter { !it.isBridge }

/** Fetches and caches `https://api.justyo.app/services` without cookies or account credentials. */
internal object ServiceCatalog {
    const val API_BASE = "https://api.justyo.app"
    private const val ENDPOINT = "$API_BASE/services"
    private const val PREFS = "services_catalog"
    private const val CACHE_KEY = "catalog_v1"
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

    fun fetch(context: Context, includeTests: Boolean = BuildConfig.DEBUG): List<ServiceEntry>? {
        val bytes = fetchBytes(ENDPOINT, MAX_CATALOG_BYTES) ?: return null
        val raw = bytes.toString(Charsets.UTF_8)
        val parsed = parseServicesCatalog(raw, includeTests) ?: return null
        memoryCache = parsed
        context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit {
            putString(CACHE_KEY, raw)
        }
        return parsed
    }

    fun cachedLogo(url: String): ImageBitmap? = logos[url]

    fun loadLogo(context: Context, url: String): ImageBitmap? {
        logos[url]?.let { return it }
        val uri = runCatching { URI(url) }.getOrNull() ?: return null
        if (!uri.scheme.equals("https", ignoreCase = true) || !uri.host.equals("api.justyo.app", ignoreCase = true)) return null
        val dir = File(context.applicationContext.cacheDir, "service-logos")
        val file = File(dir, sha256Hex(url))
        val diskBytes = if (file.isFile && file.length() in 1..MAX_LOGO_BYTES) runCatching { file.readBytes() }.getOrNull() else null
        val bytes = diskBytes ?: fetchBytes(url, MAX_LOGO_BYTES)?.also { fresh ->
            runCatching {
                dir.mkdirs()
                file.writeBytes(fresh)
            }
        } ?: return null
        val bitmap = BitmapFactory.decodeByteArray(bytes, 0, bytes.size)?.asImageBitmap() ?: return null
        logos[url] = bitmap
        return bitmap
    }

    private fun fetchBytes(url: String, maxBytes: Int): ByteArray? = runCatching {
        val request = Request.Builder().url(url).get().build()
        client.newCall(request).execute().use { response ->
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
    var loadFailed by remember { mutableStateOf(false) }
    var retryTick by remember { mutableIntStateOf(0) }
    var connections by remember { mutableStateOf<List<ConnectedService>>(emptyList()) }
    var leaving by remember { mutableStateOf<ConnectedService?>(null) }
    var busy by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }

    suspend fun loadConnections() {
        connections = withContext(Dispatchers.IO) { runCatching { repo.connectedServices() }.getOrDefault(emptyList()) }
    }

    LaunchedEffect(changed) { loadConnections() }
    LaunchedEffect(retryTick) {
        if (retryTick > 0) loadConnections()
        if (catalog.isEmpty()) loading = true
        val fetched = withContext(Dispatchers.IO) { ServiceCatalog.fetch(context) }
        if (fetched != null) {
            catalog = fetched
            loadFailed = false
        } else {
            loadFailed = catalog.isEmpty()
        }
        loading = false
    }

    val bridges = remember(catalog, connections) { bridgeItems(catalog, connections) }
    val bots = remember(catalog) { botItems(catalog) }
    val addedSkeletons = remember(friends) {
        friends.asSequence()
            .filter { it.group == null && !it.gone && !it.blocked }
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
                val supporting = listOfNotNull(item.entry.about.takeIf { it.isNotEmpty() }, status).joinToString("\n").ifEmpty { null }
                if (connection != null) {
                    Setting(
                        item.entry.name,
                        leading = { ServiceLogo(item.entry.name, item.entry.logoUrl, 36) },
                        supporting = supporting,
                        trailing = when (connection.phase) {
                            ConnectedService.Phase.CONNECTED -> { {
                                TextButton(onClick = { error = null; leaving = connection }) {
                                    Text(stringResource(R.string.services_disconnect), color = MaterialTheme.colorScheme.error)
                                }
                            } }
                            ConnectedService.Phase.CONNECTING, ConnectedService.Phase.DISCONNECTING -> { {
                                CircularProgressIndicator(Modifier.size(18.dp), strokeWidth = 2.dp)
                            } }
                        },
                    )
                } else {
                    Setting(
                        item.entry.name,
                        leading = { ServiceLogo(item.entry.name, item.entry.logoUrl, 36) },
                        supporting = supporting,
                        trailing = {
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
                        },
                        onClick = { openServiceUrl(context, item.entry.connectUrl) },
                    )
                }
            }.toTypedArray(),
        )
    }

    if (bots.isNotEmpty()) {
        Section(
            stringResource(R.string.services_bots),
            stringResource(R.string.services_bots_footer),
            *bots.map { bot ->
                val added = usernameSkeleton(bot.name) in addedSkeletons
                Setting(
                    bot.name,
                    leading = { BotServiceIcon(bot.name, bot.logoUrl, 36) },
                    supporting = bot.about.takeIf { it.isNotEmpty() },
                    value = if (added) stringResource(R.string.services_added) else null,
                    good = if (added) true else null,
                    trailing = if (added) null else { {
                        Text(
                            stringResource(R.string.md_add),
                            color = MaterialTheme.colorScheme.primary,
                            style = MaterialTheme.typography.labelLarge,
                        )
                    } },
                    onClick = {
                        onClose()
                        repo.command { invite(bot.name) }
                    },
                )
            }.toTypedArray(),
        )
    }

    if (loading && bridges.isEmpty() && bots.isEmpty()) {
        Box(Modifier.fillMaxWidth().padding(vertical = 32.dp), contentAlignment = Alignment.Center) {
            CircularProgressIndicator()
        }
    } else if (loadFailed && catalog.isEmpty()) {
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
                                error = friendlyError(context, e)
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
