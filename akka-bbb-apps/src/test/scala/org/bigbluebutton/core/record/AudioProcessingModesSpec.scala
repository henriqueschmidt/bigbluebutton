package org.bigbluebutton.core.record

import java.nio.charset.StandardCharsets
import java.nio.file.{ Files, Path, Paths }
import org.scalatest.flatspec.AnyFlatSpec

import scala.util.Success

class AudioProcessingModesSpec extends AnyFlatSpec {
  private def withTempDirectory(testBody: Path => Unit): Unit = {
    val tempDir = Files.createTempDirectory("audio-processing-modes-spec")
    try {
      testBody(tempDir)
    } finally {
      val entries = Files.list(tempDir)
      try {
        entries.forEach(Files.deleteIfExists)
      } finally {
        entries.close()
      }
      Files.deleteIfExists(tempDir)
    }
  }

  private def writeCatalog(directory: Path, content: String): Path = {
    val catalogPath = directory.resolve(AudioProcessingModes.CatalogFileName)
    Files.writeString(catalogPath, content, StandardCharsets.UTF_8)
  }

  behavior of "AudioProcessingModes"

  it should "resolve the catalog path as a sibling of clientSettingsPath" in {
    val settingsPath = "/usr/share/bigbluebutton/html5-client/private/config/settings.yml"
    val expectedCatalogPath = Paths.get(
      "/usr/share/bigbluebutton/html5-client/private/config/audio-processing-modes.json"
    )

    assert(AudioProcessingModes.catalogPathFor(settingsPath) == expectedCatalogPath)
  }

  it should "load selectable modes and browserFallback from a valid catalog file" in {
    withTempDirectory { tempDir =>
      val catalogPath = writeCatalog(
        tempDir,
        """{"selectable": ["studio", "clean"], "browserFallback": "fallback"}"""
      )

      assert(AudioProcessingModes.loadCapturedModes(catalogPath) == Set("studio", "clean", "fallback"))
    }
  }

  it should "fall back to DefaultCapturedModes when the catalog file is missing" in {
    withTempDirectory { tempDir =>
      val missingCatalogPath = tempDir.resolve(AudioProcessingModes.CatalogFileName)

      assert(AudioProcessingModes.loadCapturedModes(missingCatalogPath) == AudioProcessingModes.DefaultCapturedModes)
    }
  }

  it should "fall back to DefaultCapturedModes when the catalog file is invalid" in {
    val invalidPayloads = List(
      "{not-json",
      "{}",
      """{"selectable": null, "browserFallback": null}""",
      """{"selectable": [], "browserFallback": "browserFallback"}""",
      """{"selectable": ["standard", ""], "browserFallback": "browserFallback"}""",
      """{"selectable": ["standard", "   "], "browserFallback": "browserFallback"}""",
      """{"selectable": [" standard "], "browserFallback": "browserFallback"}""",
      """{"selectable": ["standard", null], "browserFallback": "browserFallback"}""",
      """{"selectable": ["standard", "standard"], "browserFallback": "browserFallback"}""",
      """{"selectable": ["standard"], "browserFallback": ""}""",
      """{"selectable": ["standard"], "browserFallback": "   "}""",
      """{"selectable": ["standard"], "browserFallback": " browserFallback "}""",
      """{"selectable": ["standard", "browserFallback"], "browserFallback": "browserFallback"}"""
    )

    withTempDirectory { tempDir =>
      invalidPayloads.foreach { payload =>
        assert(AudioProcessingModes.parseCatalog(payload).isFailure, s"expected failure for payload: $payload")
        val catalogPath = writeCatalog(tempDir, payload)
        assert(
          AudioProcessingModes.loadCapturedModes(catalogPath) == AudioProcessingModes.DefaultCapturedModes,
          s"expected default fallback for payload: $payload"
        )
      }
    }
  }

  behavior of "DefaultCapturedModes"

  it should "match the shipped catalog in bigbluebutton-html5/private/config/audio-processing-modes.json" in {
    val shippedCatalogPath = Paths.get("../bigbluebutton-html5/private/config/audio-processing-modes.json").normalize()
    assert(
      Files.exists(shippedCatalogPath),
      s"expected to find ${shippedCatalogPath} relative to the akka-bbb-apps project base dir"
    )

    assert(AudioProcessingModes.readCatalog(shippedCatalogPath) == Success(AudioProcessingModes.DefaultCapturedModes))
  }
}
