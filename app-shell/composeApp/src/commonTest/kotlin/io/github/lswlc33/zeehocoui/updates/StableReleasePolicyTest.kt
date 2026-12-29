package io.github.lswlc33.zeehocoui.updates

import kotlinx.serialization.json.*
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlin.test.assertFailsWith

class StableReleasePolicyTest {
    private val sha = "5d3f4b2a59c2e1de4b5f8120f0f0f0f0a1b2c3d4e5f60718293a4b5c6d7e8f90"
    private val ipa = "https://lswlc33.github.io/zeeho-3d-models/app/zeehocoui-ios.ipa"

    private fun manifest(
        code: Long = 65,
        name: String = "0.22.0",
        platform: String = "ios",
        channel: String = "release",
        packageName: String = StableReleasePolicy.PACKAGE_NAME,
        url: String = ipa,
        digest: String = sha,
        size: Long = 42_000_000,
        notes: String = "修复地图黑屏。\n新增车机投屏。",
        schema: Int = 1,
    ): String = buildJsonObject {
        put("schema", schema); put("platform", platform); put("channel", channel)
        put("versionCode", code); put("versionName", name); put("packageName", packageName)
        put("url", url); put("sha256", digest); put("size", size); put("notes", notes)
        put("releasedAt", "2026-12-14T00:00:00Z")
    }.toString()

    @Test fun validManifestRoundTrips() {
        val record = StableReleasePolicy.parse(manifest())
        assertEquals(65L, record?.versionCode); assertEquals("0.22.0", record?.versionName)
        assertEquals(ipa, record?.url); assertEquals(sha, record?.sha256); assertEquals(42_000_000L, record?.sizeBytes)
        assertTrue(StableReleasePolicy.isNewer(record!!, 64))
        assertFalse(StableReleasePolicy.isNewer(record, 65))
        assertFalse(StableReleasePolicy.isNewer(record, 66))
    }

    @Test fun rejectsManifestThatIsNotTheStableIosSource() {
        assertNull(StableReleasePolicy.parse(manifest(platform = "android")))
        assertNull(StableReleasePolicy.parse(manifest(channel = "prerelease")))
        assertNull(StableReleasePolicy.parse(manifest(packageName = "io.github.lswlc33.zeehocoui")))
        assertNull(StableReleasePolicy.parse(manifest(schema = 2)))
        assertNull(StableReleasePolicy.parse("[]"))
        assertNull(StableReleasePolicy.parse("not json"))
        assertNull(StableReleasePolicy.parse(manifest(code = 0)))
        assertNull(StableReleasePolicy.parse(manifest(code = 2_100_000_001)))
        assertNull(StableReleasePolicy.parse(manifest(name = "v0.22.0")))
        assertNull(StableReleasePolicy.parse(manifest(digest = "abc")))
        assertNull(StableReleasePolicy.parse(manifest(size = 0)))
        assertNull(StableReleasePolicy.parse(manifest(size = 513L * 1024 * 1024)))
    }

    @Test fun rejectsUrlsThatCouldRedirectOffTheArtifactRepository() {
        assertNull(StableReleasePolicy.parse(manifest(url = "http://lswlc33.github.io/zeeho-3d-models/app/zeehocoui-ios.ipa")))
        assertNull(StableReleasePolicy.parse(manifest(url = "https://example.com/app/zeehocoui-ios.ipa")))
        assertNull(StableReleasePolicy.parse(manifest(url = "https://lswlc33.github.io/zeeho-3d-models/app/zeehocoui-ios.apk")))
        assertNull(StableReleasePolicy.parse(manifest(url = ipa + "?raw=1")))
        assertNull(StableReleasePolicy.parse(manifest(url = ipa + "#frag")))
        assertTrue(StableReleasePolicy.parse(manifest(url = ipa.replace("lswlc33.github.io", "raw.githubusercontent.com"))) != null)
        assertTrue(StableReleasePolicy.parse(manifest(url = ipa.replace("lswlc33.github.io", "cdn.jsdelivr.net"))) != null)
    }

    @Test fun oversizedBodiesAreErrorsNotStaleResults() {
        // 响应体超限是错误，不是“已是最新”；说明超限只是这条清单无效。
        assertFailsWith<IllegalArgumentException> { StableReleasePolicy.parse(manifest(notes = "x".repeat(70 * 1024))) }
        assertNull(StableReleasePolicy.parse(manifest(notes = "x".repeat(17 * 1024))))
        assertTrue(StableReleasePolicy.parse(manifest(notes = "x".repeat(16 * 1024))) != null)
    }

    @Test fun versionCodeMustBePositiveToCompare() {
        assertFalse(StableReleasePolicy.isNewer(StableReleasePolicy.parse(manifest())!!, 0))
        assertFalse(StableReleasePolicy.isNewer(StableReleasePolicy.parse(manifest())!!, -1))
    }
}
