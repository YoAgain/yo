package app.justyo.android

import android.app.LocaleConfig
import android.app.LocaleManager
import android.content.Context
import android.os.LocaleList
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.RadioButton
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.unit.dp
import java.util.Locale

/** Settings' language (#39): Auto (the phone's) or one of those Settings has, as Android's per-app language (so it is
 *  also in Android's Settings › Apps › Yo › Language) and kept on this device only. Only Settings has translations
 *  (res/values-<code>/settings.xml; a language is added by adding its file, AGP lists it in the locale config): the
 *  rest of Yo has none and stays English whatever is chosen. MainActivity takes the change itself (configChanges),
 *  so it applies at once and the sheet stays where it was. */
internal object SettingsLanguage {
    private fun manager(context: Context) = context.getSystemService(LocaleManager::class.java)

    /** The language chosen here; null: Auto. */
    fun chosen(context: Context): Locale? = manager(context).applicationLocales.takeUnless { it.isEmpty }?.get(0)

    /** English first, then the others by their code. */
    fun available(context: Context): List<Locale> {
        val list = LocaleConfig(context).supportedLocales ?: LocaleList.forLanguageTags("en")
        return (0 until list.size()).map { list[it] }.sortedWith(compareBy({ it.language != "en" }, { it.toLanguageTag() }))
    }

    fun choose(context: Context, locale: Locale?) {
        manager(context).applicationLocales = locale?.let { LocaleList(it) } ?: LocaleList.getEmptyLocaleList()
    }

    /** A language's name in that language ("Deutsch", "Français", "日本語"). */
    fun name(locale: Locale): String = locale.getDisplayName(locale).replaceFirstChar { it.titlecase(locale) }
}

/** Look › Language: Auto, then each language in its own name; a short phone scrolls the list. */
@Composable internal fun LanguageDialog(onClose: () -> Unit) {
    val context = LocalContext.current
    val chosen = SettingsLanguage.chosen(context)?.toLanguageTag()
    val choices = listOf<Locale?>(null) + SettingsLanguage.available(context)
    AlertDialog(
        onDismissRequest = onClose,
        title = { Text(stringResource(R.string.settings_language)) },
        text = {
            Column(Modifier.selectableGroup().verticalScroll(rememberScrollState())) {
                choices.forEach { locale ->
                    val selected = locale?.toLanguageTag() == chosen
                    Row(
                        Modifier.fillMaxWidth().heightIn(min = 48.dp).selectable(selected, role = Role.RadioButton) {
                            onClose()
                            if (!selected) SettingsLanguage.choose(context, locale)
                        },
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        RadioButton(selected, onClick = null)
                        Text(locale?.let(SettingsLanguage::name) ?: stringResource(R.string.settings_language_auto),
                            Modifier.padding(start = 16.dp), maxLines = 1)
                    }
                }
            }
        },
        confirmButton = {},
        dismissButton = { TextButton(onClick = onClose) { Text(stringResource(R.string.settings_cancel)) } },
    )
}
