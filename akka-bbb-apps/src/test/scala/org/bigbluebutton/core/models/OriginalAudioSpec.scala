package org.bigbluebutton.core.models

import org.bigbluebutton.common2.domain.RecordProp
import org.bigbluebutton.common2.msgs._
import org.bigbluebutton.common2.util.JsonUtil
import org.bigbluebutton.core.api.LiveKitMintTimeoutInternalMsg
import org.bigbluebutton.core.running.HandlerHelpers
import org.scalatest.flatspec.AnyFlatSpec

class OriginalAudioSpec extends AnyFlatSpec {
  private val decoder = new Deserializer {}
  private val policy = RecordProp(true, false, true, false, false)

  private def readPolicy(name: String, json: String) = {
    val envelope = JsonUtil.toJson(BbbCoreEnvelope(name, Map("sender" -> "test")))
    val message = s"""{"envelope":$envelope,"core":{"body":{"props":{"recordProp":$json}}}}"""
    val node = decoder.toBbbCommonEnvJsNodeMsg(message).get.core.at("/body/props/recordProp")
    JsonUtil.fromJson[RecordProp](node.toString)
  }

  "The recording policy" should "keep the legacy payload when disabled and accept it on both message paths" in {
    val legacy = JsonUtil.toJson(policy)
    assert(!legacy.contains("recordOriginalAudio"))
    val enabled = policy.copy(recordOriginalAudio = true)
    for (name <- Seq(CreateMeetingReqMsg.NAME, MeetingCreatedEvtMsg.NAME)) {
      assert(readPolicy(name, legacy).get == policy)
      assert(readPolicy(name, JsonUtil.toJson(enabled)).get == enabled)
    }
  }

  it should "keep other recording fields mandatory" in {
    val incomplete = JsonUtil.toJson(policy).replace(""","keepEvents":false""", "")
    assert(readPolicy(CreateMeetingReqMsg.NAME, incomplete).isFailure)
  }

  private val grant = HandlerHelpers.buildOriginalAudioGrant("group")
  private val request = LiveKitMembership("user", grant.room, HandlerHelpers.OriginalAudioPurpose,
    grant, LiveKitParticipantMetadata("group", "voice"), None, mintNonce = 42L)

  "An original audio request" should "retry across a short outage and stop after three retries" in {
    val first = LiveKitMintTimeoutInternalMsg(request.userId, request.roomName, request.mintNonce)
    val second = first.nextAttempt.get
    val third = second.nextAttempt.get
    val fourth = third.nextAttempt.get
    assert(Seq(first, second, third).map(_.timeoutSeconds) == Seq(10, 20, 40))
    assert(fourth.nextAttempt.isEmpty)
    assert(request.matchesMint(fourth.mintNonce))
    assert(!request.copy(mintNonce = 43L).matchesMint(second.mintNonce))
  }

  it should "keep a usable token during a refresh and invalidate stale timeouts on success" in {
    val received = request.withToken("first")
    assert(!received.matchesMint(request.mintNonce))
    val refresh = LiveKitMintTimeoutInternalMsg(received.userId, received.roomName, received.mintNonce)
    assert(received.token.contains("first"))
    assert(received.matchesMint(refresh.nextAttempt.get.mintNonce))
    assert(!received.withToken("next").matchesMint(refresh.mintNonce))
  }

  "Ending a breakout" should "remove both rooms for all listeners and leave the parent room intact" in {
    val parent = HandlerHelpers.originalAudioRoom("parent")
    val rooms = scala.collection.mutable.Set("group", "audio-original:group", parent, "parent", "other")
    val memberships = new LiveKitMemberships("parent") {
      override private[models] def deleteByRoom(room: String): Vector[LiveKitMembership] = {
        rooms.remove(room)
        Vector.empty
      }
    }
    HandlerHelpers.removeBreakoutMemberships(memberships, "group")
    HandlerHelpers.removeBreakoutMemberships(memberships, "group")
    assert(rooms == Set(parent, "parent", "other"))
  }
}
