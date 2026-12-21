package app.justyo.android

import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.ui.autofill.ContentType
import androidx.compose.ui.semantics.SemanticsPropertyReceiver
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.contentType
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.input.KeyboardType

/** The sign-in's recovery key field to password managers, which fill it as a password (#61), and to TalkBack. */
internal fun SemanticsPropertyReceiver.recoveryKeyField(label: String) {
    contentDescription = label
    contentType = ContentType.Password
}

/** A password's keyboard: it corrects, suggests and learns nothing. The field still shows the key as typed. */
internal val RecoveryKeyKeyboard = KeyboardOptions(autoCorrectEnabled = false,
    capitalization = KeyboardCapitalization.None, keyboardType = KeyboardType.Password, imeAction = ImeAction.Go)
