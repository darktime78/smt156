package io.panelassistant.android.device.profile

import io.panelassistant.android.BuildConfig
import io.panelassistant.android.input.AccessibilityKeyRouter
import io.panelassistant.android.input.ButtonBus
import io.panelassistant.android.input.EvdevButtonClient
import io.panelassistant.android.testsupport.scratchDirectory
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The ZX-SMT156 IR receiver is the `fdd70030.pwm` input device. Its remote keys are named Android inputs:
 * they arrive through the accessibility key capture with no helper and no root, and only keys from that
 * device are reported as the panel's IR keys.
 */
class ZxSmt156IrTest {
    private fun selected(): io.panelassistant.android.device.DeviceProfile {
        val directory = scratchDirectory("smt156-ir").toFile()
        val prefs = object : ProfilePreferences {
            private val values = mutableMapOf<String, Any?>()
            override fun getString(key: String, default: String) = values[key] as? String ?: default
            override fun getLong(key: String, default: Long) = values[key] as? Long ?: default
            override fun put(vararg values: Pair<String, Any?>): Boolean { this.values.putAll(values); return true }
        }
        return try {
            RuntimeProfileRegistry(directory, prefs, BundledProfileFixtures::rawByName,
                DeviceFacts("rk3566_t", "rk3566_t", "", "ZX-SMT156-R128V1.2B"), BuildConfig.VERSION_NAME, { 1_000L })
                .resolveForStartup().profile
        } finally { directory.deleteRecursively() }
    }

    @Test fun `IR keys are named inputs of the fdd70030 pwm receiver`() {
        val document = BundledProfileFixtures.bundledById.getValue("zx-smt156").document
        val keys = document.input.evdevButtons
        assertTrue(keys.isNotEmpty())
        assertTrue(keys.size <= 32)
        assertTrue(keys.toString(), keys.all { it.deviceName == RECEIVER && it.node.isEmpty() && !it.grab && !it.sw })
        assertEquals(keys.size, keys.map { it.code }.toSet().size)
        assertTrue("input.android-keys" in document.requires.drivers)
        val errors = ProfileValidator.validate(document, BuildConfig.VERSION_NAME, bundled = true)
            .filter { it.severity == ProfileIssueSeverity.ERROR }
        assertTrue(errors.toString(), errors.isEmpty())
    }

    @Test fun `receiver keys reach the button bus and the same codes from another device do not`() {
        val profile = selected()
        assertEquals("zx-smt156", profile.id)
        val buttons = mutableListOf<String>()
        val consumer = ButtonBus.subscribe(buttons::add)
        try {
            // Named inputs start no helper thread.
            EvdevButtonClient.start(profile.evdevButtons)
            assertEquals(EvdevButtonClient.State.STOPPED, EvdevButtonClient.snapshot().state)
            for (key in profile.evdevButtons) {
                assertFalse(AccessibilityKeyRouter.dispatch(RECEIVER, key.code, true, 0, key.eventType))
                AccessibilityKeyRouter.dispatch(RECEIVER, key.code, true, 1, key.eventType)
                AccessibilityKeyRouter.dispatch(RECEIVER, key.code, false, 0, key.eventType)
            }
            val first = profile.evdevButtons.first()
            for (name in listOf("USB keyboard", "fdd70030.pwm-extra", null)) {
                AccessibilityKeyRouter.dispatch(name, first.code, true, 0, first.eventType)
            }
            assertEquals(profile.evdevButtons.map { it.eventType }, buttons)
        } finally {
            EvdevButtonClient.stop()
            consumer.close()
        }
    }

    private companion object {
        const val RECEIVER = "fdd70030.pwm"
    }
}
