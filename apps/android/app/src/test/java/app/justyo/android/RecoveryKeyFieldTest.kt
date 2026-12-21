package app.justyo.android

import androidx.compose.ui.autofill.ContentType
import androidx.compose.ui.semantics.SemanticsConfiguration
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.input.KeyboardType
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import uniffi.oy.newRecoveryKey

class RecoveryKeyFieldTest {
    /** Password managers fill it only as a password (#61); TalkBack still says its name. */
    @Test fun passwordManagersSeeAPassword() {
        val field = SemanticsConfiguration().apply { recoveryKeyField("Recovery Key") }
        assertEquals(ContentType.Password, field[SemanticsProperties.ContentType])
        assertEquals(listOf("Recovery Key"), field[SemanticsProperties.ContentDescription])
    }

    /** Nothing the keyboard changes, suggests or learns. */
    @Test fun theKeyboardLeavesTheKeyAlone() {
        assertEquals(false, RecoveryKeyKeyboard.autoCorrectEnabled)
        assertEquals(KeyboardCapitalization.None, RecoveryKeyKeyboard.capitalization)
        assertEquals(KeyboardType.Password, RecoveryKeyKeyboard.keyboardType)
    }

    /** What a manager holds, filled or pasted whole: the key alone, in its blocks, or all of the text Yo shares. */
    @Test fun aFilledKeyIsReadHoweverItWasKept() {
        val key = newRecoveryKey()
        val blocks = key.chunked(4).joinToString(" ")
        for (kept in listOf(key, blocks, "$blocks\n", key.uppercase(), "Yo recovery key for MIA: $blocks"))
            assertEquals(key, parsedRecoveryKey(kept))
        assertNull(parsedRecoveryKey(key.dropLast(1)))
        assertNull(parsedRecoveryKey("a password"))
    }
}
