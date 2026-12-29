package io.github.lswlc33.zeehocoui.ui

import io.github.lswlc33.zeehocoui.vehicle.settings.CouiVehicleSettingPolicy
import kotlin.test.Test
import kotlin.test.assertFalse
import kotlin.test.assertTrue

class CustomDriveModeModelPolicyTest {
    @Test
    fun onlyKnownNonIModelsExposeCustomDriveMode() {
        listOf("AE2", "AE3", "AE4 MY25", "AE5 Pro", "AE6", "AE7", "SEPLUS").forEach {
            assertTrue(CouiVehicleSettingPolicy.customDriveModeSupported(it), it)
        }
        listOf("", "unknown", "ZEEHO", "AE5i Pro", "AE4i", "ae 4 i").forEach {
            assertFalse(CouiVehicleSettingPolicy.customDriveModeSupported(it), it)
        }
    }
}
