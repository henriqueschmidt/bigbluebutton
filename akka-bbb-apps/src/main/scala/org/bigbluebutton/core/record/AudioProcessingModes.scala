package org.bigbluebutton.core.record

import java.nio.charset.StandardCharsets
import java.nio.file.{ Files, Path, Paths }
import org.bigbluebutton.ClientSettings
import org.bigbluebutton.common2.util.JsonUtil
import org.slf4j.LoggerFactory

import scala.util.{ Failure, Success, Try }

object AudioProcessingModes {
  private case class ModeCatalog(selectable: List[String], browserFallback: String)

  private val log = LoggerFactory.getLogger(getClass)

  val CatalogFileName = "audio-processing-modes.json"

  // Fallback used when audio-processing-modes.json cannot be read or parsed
  // (for example, in non-packaged or build-from-source deployments).
  // Keep in sync with bigbluebutton-html5/private/config/audio-processing-modes.json.
  val DefaultCapturedModes: Set[String] =
    Set("voiceIsolation", "advanced", "standard", "original", "browserFallback")

  lazy val capturedModes: Set[String] =
    loadCapturedModes(catalogPathFor(ClientSettings.clientSettingsPath))

  def catalogPathFor(clientSettingsPath: String): Path =
    Paths.get(clientSettingsPath).resolveSibling(CatalogFileName)

  def loadCapturedModes(catalogPath: Path): Set[String] = {
    readCatalog(catalogPath) match {
      case Success(modes) =>
        log.info("Loaded audio processing modes [{}] from {}", formatModes(modes), catalogPath)
        modes
      case Failure(error) =>
        log.error(
          s"Could not load audio processing modes from $catalogPath; " +
            s"falling back to default modes [${formatModes(DefaultCapturedModes)}]",
          error
        )
        DefaultCapturedModes
    }
  }

  private[record] def readCatalog(catalogPath: Path): Try[Set[String]] =
    for {
      rawJson <- Try(Files.readString(catalogPath, StandardCharsets.UTF_8))
      modes <- parseCatalog(rawJson)
    } yield modes

  private[record] def parseCatalog(rawJson: String): Try[Set[String]] =
    JsonUtil.fromJson[ModeCatalog](rawJson).flatMap(validateCatalog)

  private def validateCatalog(catalog: ModeCatalog): Try[Set[String]] = Try {
    require(catalog != null, "Audio processing modes catalog must not be null")
    require(
      catalog.selectable != null && catalog.selectable.nonEmpty,
      "Audio processing modes catalog is missing selectable modes"
    )
    require(
      catalog.selectable.forall(isValidModeName),
      "Selectable audio processing modes must be non-empty trimmed strings"
    )
    require(
      catalog.selectable.distinct.size == catalog.selectable.size,
      "Selectable audio processing modes must not contain duplicates"
    )
    require(
      isValidModeName(catalog.browserFallback),
      "Audio processing modes catalog has a missing or invalid browserFallback mode"
    )
    require(
      !catalog.selectable.contains(catalog.browserFallback),
      "Browser fallback mode must be distinct from selectable audio processing modes"
    )

    catalog.selectable.toSet + catalog.browserFallback
  }

  private def isValidModeName(mode: String): Boolean =
    mode != null && mode.nonEmpty && mode.trim == mode

  private def formatModes(modes: Set[String]): String =
    modes.toList.sorted.mkString(", ")
}
