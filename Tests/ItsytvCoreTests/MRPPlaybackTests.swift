import Foundation
import XCTest
@testable import ItsytvCore

final class MRPPlaybackTests: XCTestCase {
    private func path(_ bundle: String, player: String = "MediaRemote-DefaultPlayer") -> MRP_PlayerPath {
        var path = MRP_PlayerPath()
        path.client.bundleIdentifier = bundle
        path.player.identifier = player
        return path
    }

    private func select(_ path: MRP_PlayerPath?, on manager: MRPManager) {
        var selection = MRP_NowPlayingPlayerEvent()
        if let path { selection.playerPath = path }
        var message = MRP_ProtocolMessage()
        message.type = .setNowPlayingPlayerMessage
        message.MRP_setNowPlayingPlayerMessage = selection
        manager.handleMessage(message)
    }

    private func send(_ state: MRP_SetStateMessage, to manager: MRPManager) {
        var message = MRP_ProtocolMessage()
        message.type = .setStateMessage
        message.MRP_setStateMessage = state
        manager.handleMessage(message)
    }

    func testAirPlayMetadataMergesPartialUpdatesAndClearsWhenPlayerIsRemoved() {
        let manager = MRPManager()
        let airplay = path("com.apple.TVAirPlay")
        select(airplay, on: manager)
        var state = MRP_SetStateMessage()
        state.playerPath = airplay
        state.playbackState = .playing
        state.nowPlayingInfo.artist = "Artist"
        state.nowPlayingInfo.album = "Album"
        var item = MRP_ContentItem()
        item.identifier = "track"
        item.metadata.title = "Track"
        item.metadata.artworkURL = "https://is1-ssl.mzstatic.com/image.png"
        item.artworkData = Data([1, 2, 3])
        state.playbackQueue.location = 4
        state.playbackQueue.contentItems = [item]
        send(state, to: manager)
        XCTAssertEqual(manager.nowPlaying?.artist, "Artist")
        XCTAssertEqual(manager.nowPlaying?.album, "Album")
        XCTAssertEqual(manager.nowPlaying?.artworkURL, item.metadata.artworkURL)

        var patch = MRP_ContentItem()
        patch.identifier = "track"
        patch.metadata.elapsedTime = 12
        var update = MRP_UpdateContentItemMessage()
        update.playerPath = airplay
        update.contentItems = [patch]
        var message = MRP_ProtocolMessage()
        message.type = .updateContentItemMessage
        message.MRP_updateContentItemMessage = update
        manager.handleMessage(message)
        XCTAssertEqual(manager.nowPlaying?.title, "Track")
        XCTAssertEqual(manager.nowPlaying?.artworkData, item.artworkData)
        XCTAssertEqual(manager.nowPlaying?.elapsedTime, 12)
        state = MRP_SetStateMessage()
        state.playerPath = airplay
        state.playbackState = .paused
        state.supportedCommands = MRP_SupportedCommands()
        send(state, to: manager)
        XCTAssertEqual(manager.nowPlaying?.title, "Track")
        XCTAssertFalse(manager.nowPlaying?.isPlaying ?? true)

        message = MRP_ProtocolMessage()
        message.type = .removePlayerMessage
        message.MRP_removePlayerMessage.playerPath = airplay
        manager.handleMessage(message)
        XCTAssertNil(manager.nowPlaying)
        state.playbackState = .playing
        state.nowPlayingInfo.title = "Late AirPlay activity"
        send(state, to: manager)
        XCTAssertNil(manager.nowPlaying)
    }

    func testQueueReplyEnrichesCurrentItemWithoutResettingPlayback() {
        let manager = MRPManager()
        let airplay = path("com.apple.tvairplayd")
        select(airplay, on: manager)
        var state = MRP_SetStateMessage()
        state.playerPath = airplay
        state.playbackState = .playing
        var item = MRP_ContentItem()
        item.identifier = "track"
        item.metadata.title = "Track"
        item.metadata.duration = 222
        item.metadata.elapsedTime = 13
        state.playbackQueue.location = 4
        state.playbackQueue.contentItems = [item]
        send(state, to: manager)

        var reply = MRP_ProtocolMessage()
        reply.type = .setStateMessage
        reply.MRP_setStateMessage.nowPlayingInfo.artist = "Artist"
        reply.MRP_setStateMessage.nowPlayingInfo.album = "Album"
        var enriched = MRP_ContentItem()
        enriched.metadata.mediaType = 1
        enriched.metadata.elapsedTime = 0
        enriched.artworkData = Data([1, 2, 3])
        reply.MRP_setStateMessage.playbackQueue.location = 4
        reply.MRP_setStateMessage.playbackQueue.contentItems = [enriched]
        manager.mergeMetadataReply(reply, expectedTitle: "Track", expectedItemIdentifier: "track")
        XCTAssertEqual(manager.nowPlaying?.artist, "Artist")
        XCTAssertEqual(manager.nowPlaying?.album, "Album")
        XCTAssertEqual(manager.nowPlaying?.artworkData, enriched.artworkData)
        XCTAssertEqual(manager.nowPlaying?.mediaType, "music")
        XCTAssertEqual(manager.nowPlaying?.elapsedTime, 13)

        item.identifier = "next"
        item.metadata.title = "Next"
        state.playbackQueue.contentItems = [item]
        send(state, to: manager)
        manager.mergeMetadataReply(reply, expectedTitle: "Track", expectedItemIdentifier: "track")
        XCTAssertNil(manager.nowPlaying?.artworkData)
        XCTAssertNil(manager.nowPlaying?.artist)

        var artwork = MRP_ProtocolMessage()
        artwork.type = .setArtworkMessage
        artwork.MRP_setArtworkMessage.jpegData = Data([4, 5, 6])
        manager.mergeMetadataReply(artwork, expectedTitle: "Next", expectedItemIdentifier: "next")
        XCTAssertEqual(manager.nowPlaying?.artworkData, artwork.MRP_setArtworkMessage.jpegData)
    }

    func testActiveClientWithoutPlaybackKeepsNameAndAcceptsItsCustomPlayer() {
        let manager = MRPManager()
        let active = path("org.example.television", player: "LivePlayer")
        var message = MRP_ProtocolMessage()
        message.type = .setNowPlayingClientMessage
        message.MRP_setNowPlayingClientMessage.client.bundleIdentifier = active.client.bundleIdentifier
        message.MRP_setNowPlayingClientMessage.client.displayName = "Example TV"
        manager.handleMessage(message)
        XCTAssertEqual(manager.activeAppBundleID, active.client.bundleIdentifier)
        XCTAssertEqual(manager.activeAppName, "Example TV")
        XCTAssertNil(manager.nowPlaying)

        var state = MRP_SetStateMessage()
        state.playerPath = active
        state.playbackState = .playing
        state.nowPlayingInfo.title = "Live"
        send(state, to: manager)
        XCTAssertEqual(manager.nowPlaying?.title, "Live")

        state = MRP_SetStateMessage()
        state.playerPath = active
        state.playbackState = .stopped
        send(state, to: manager)
        XCTAssertNil(manager.nowPlaying)
        XCTAssertEqual(manager.activeAppName, "Example TV")
    }

    func testBackgroundPlayerCannotReplaceAirPlayAndStopClearsMetadata() {
        let manager = MRPManager()
        let airplay = path("airplay")
        let background = path("music")
        select(airplay, on: manager)
        var state = MRP_SetStateMessage()
        state.playerPath = airplay
        state.playbackState = .playing
        state.nowPlayingInfo.title = "AirPlay source"
        send(state, to: manager)
        state.playerPath = background
        state.nowPlayingInfo.title = "Background source"
        send(state, to: manager)
        XCTAssertEqual(manager.nowPlaying?.title, "AirPlay source")
        state = MRP_SetStateMessage()
        state.playerPath = airplay
        state.playbackState = .stopped
        send(state, to: manager)
        XCTAssertNil(manager.nowPlaying)
        select(background, on: manager)
        XCTAssertEqual(manager.nowPlaying?.title, "Background source")
        select(nil, on: manager)
        XCTAssertNil(manager.nowPlaying)
    }

    func testDeviceInfoReportsOnlyGroupedHomePods() {
        let manager = MRPManager()
        var speaker = MRP_DeviceInfoMessage()
        speaker.name = "Living Room"
        speaker.modelID = "AudioAccessory6,1"
        var display = MRP_DeviceInfoMessage()
        display.name = "Television"
        display.modelID = "AppleTV14,1"
        var message = MRP_ProtocolMessage()
        message.type = .deviceInfoUpdateMessage
        message.MRP_deviceInfoMessage.name = "Apple TV"
        message.MRP_deviceInfoMessage.groupedDevices = [speaker, display]
        manager.handleMessage(message)
        XCTAssertEqual(manager.homePodOutputs, ["Living Room"])
        manager.disconnect()
        XCTAssertTrue(manager.homePodOutputs.isEmpty)
    }
}
