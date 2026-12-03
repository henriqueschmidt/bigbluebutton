package org.bigbluebutton.core.record

import java.nio.file.{ Files, Paths }
import org.bigbluebutton.ClientSettings
import org.bigbluebutton.common2.util.JsonUtil
import org.slf4j.LoggerFactory

import scala.util.{ Failure, Success, Try }

private[core] object AudioProcessingModes {
  private case class Catalog(selectable: List[String], browserFallback: String)
  private val log = LoggerFactory.getLogger(getClass)

  lazy val captured: Set[String] = {
    // The HTML5 bundle and Akka both consume this catalog, shipped next to settings.yml.
    val path = Paths.get(ClientSettings.clientSettingsPath).resolveSibling("audio-processing-modes.json")
    val loaded = for {
      json <- Try(Files.readString(path))
      catalog <- JsonUtil.fromJson[Catalog](json)
    } yield {
      require(catalog.selectable.nonEmpty && catalog.selectable.forall(_.nonEmpty), "Missing selectable audio modes")
      require(catalog.browserFallback.nonEmpty && !catalog.selectable.contains(catalog.browserFallback),
        "Browser fallback must be a distinct capture mode")
      catalog.selectable.toSet + catalog.browserFallback
    }

    loaded match {
      case Success(modes) => modes
      case Failure(error) =>
        log.error(s"Could not load audio processing modes from $path; audio mode events will be dropped", error)
        Set.empty[String]
    }
  }
}
