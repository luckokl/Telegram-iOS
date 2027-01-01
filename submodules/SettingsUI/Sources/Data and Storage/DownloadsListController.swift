import Foundation
import UIKit
import Display
import AsyncDisplayKit
import SwiftSignalKit
import TelegramCore
import TelegramPresentationData
import ItemListUI
import PresentationDataUtils
import TelegramStringFormatting
import AccountContext
import FetchManagerImpl
import GalleryUI
import SaveToCameraRoll
import UndoUI

/// Settings -> 下载: the real download list (the same data as the chat-list search Downloads pane):
/// in-progress fetches from `FetchManagerImpl.entriesSummary` with live progress, plus recently
/// completed downloads from `context.engine.resources.recentDownloads()`. Tapping a row plays it
/// (streaming while still downloading); long-press offers save / pause / resume / delete / go to
/// message, and the top-right 选择 button enters multi-select delete mode.

private struct DownloadsListSelectionKey: Equatable, Hashable {
    let messageId: EngineMessage.Id
    let resourceId: String
    let isCompleted: Bool
}

private struct DownloadsListControllerState: Equatable {
    var isSelecting: Bool = false
    var selected: Set<DownloadsListSelectionKey> = []
}

private final class DownloadsListControllerArguments {
    let openMessage: (EngineMessage.Id) -> Void
    let playMessage: (EngineMessage.Id) -> Void
    let longPressCompleted: (EngineMessage.Id, String, String) -> Void
    let longPressInProgress: (EngineMessage.Id, String, String, Bool) -> Void
    let toggleSelection: (DownloadsListSelectionKey) -> Void
    let pauseAll: () -> Void
    let resumeAll: () -> Void
    let deleteSelected: () -> Void
    let clearCompleted: () -> Void
    let openStorageSettings: () -> Void

    init(openMessage: @escaping (EngineMessage.Id) -> Void, playMessage: @escaping (EngineMessage.Id) -> Void, longPressCompleted: @escaping (EngineMessage.Id, String, String) -> Void, longPressInProgress: @escaping (EngineMessage.Id, String, String, Bool) -> Void, toggleSelection: @escaping (DownloadsListSelectionKey) -> Void, pauseAll: @escaping () -> Void, resumeAll: @escaping () -> Void, deleteSelected: @escaping () -> Void, clearCompleted: @escaping () -> Void, openStorageSettings: @escaping () -> Void) {
        self.openMessage = openMessage
        self.playMessage = playMessage
        self.longPressCompleted = longPressCompleted
        self.longPressInProgress = longPressInProgress
        self.toggleSelection = toggleSelection
        self.pauseAll = pauseAll
        self.resumeAll = resumeAll
        self.deleteSelected = deleteSelected
        self.clearCompleted = clearCompleted
        self.openStorageSettings = openStorageSettings
    }
}

private enum DownloadsListSection: Int32 {
    case inProgress
    case completed
    case actions
}

private enum DownloadsListIconKind: Equatable {
    case video
    case photo
    case file

    var icon: UIImage? {
        switch self {
        case .video:
            return PresentationResourcesSettings.videos
        case .photo:
            return PresentationResourcesSettings.photos
        case .file:
            return PresentationResourcesSettings.files
        }
    }
}

private struct DownloadsListRowData: Equatable {
    let messageId: EngineMessage.Id
    let resourceId: String
    let title: String
    let detail: String
    let status: String
    let progress: Float?
    let iconKind: DownloadsListIconKind
    let isSelecting: Bool
    let isSelected: Bool
    let isPaused: Bool
}

private enum DownloadsListEntryId: Equatable, Hashable {
    case index(Int)
    case row(String)
}

private enum DownloadsListEntry: ItemListNodeEntry {
    case inProgressHeader
    case pauseAll
    case resumeAll
    case inProgressRow(index: Int, row: DownloadsListRowData)
    case completedHeader
    case completedRow(index: Int, row: DownloadsListRowData)
    case empty
    case deleteSelected(count: Int)
    case clearCompleted
    case storageSettings

    var section: ItemListSectionId {
        switch self {
        case .inProgressHeader, .pauseAll, .resumeAll, .inProgressRow:
            return DownloadsListSection.inProgress.rawValue
        case .completedHeader, .completedRow, .empty:
            return DownloadsListSection.completed.rawValue
        case .deleteSelected, .clearCompleted, .storageSettings:
            return DownloadsListSection.actions.rawValue
        }
    }

    var stableId: DownloadsListEntryId {
        switch self {
        case .inProgressHeader:
            return .index(0)
        case .pauseAll:
            return .index(6)
        case .resumeAll:
            return .index(7)
        case let .inProgressRow(_, row):
            return .row("inProgress-\(row.messageId.peerId.toInt64())-\(row.messageId.namespace)-\(row.messageId.id)")
        case .completedHeader:
            return .index(1)
        case let .completedRow(_, row):
            return .row("completed-\(row.messageId.peerId.toInt64())-\(row.messageId.namespace)-\(row.messageId.id)")
        case .empty:
            return .index(2)
        case .deleteSelected:
            return .index(5)
        case .clearCompleted:
            return .index(3)
        case .storageSettings:
            return .index(4)
        }
    }

    private var sortKey: (Int, Int) {
        switch self {
        case .inProgressHeader:
            return (0, 0)
        case .pauseAll:
            return (0, 1)
        case .resumeAll:
            return (0, 2)
        case let .inProgressRow(index, _):
            return (0, index + 3)
        case .completedHeader:
            return (1, 0)
        case let .completedRow(index, _):
            return (1, index + 1)
        case .empty:
            return (1, 1)
        case .deleteSelected:
            return (2, 0)
        case .clearCompleted:
            return (2, 1)
        case .storageSettings:
            return (2, 2)
        }
    }

    static func ==(lhs: DownloadsListEntry, rhs: DownloadsListEntry) -> Bool {
        switch lhs {
        case .inProgressHeader:
            if case .inProgressHeader = rhs {
                return true
            }
            return false
        case .pauseAll:
            if case .pauseAll = rhs {
                return true
            }
            return false
        case .resumeAll:
            if case .resumeAll = rhs {
                return true
            }
            return false
        case let .inProgressRow(lhsIndex, lhsRow):
            if case let .inProgressRow(rhsIndex, rhsRow) = rhs, lhsIndex == rhsIndex, lhsRow == rhsRow {
                return true
            }
            return false
        case .completedHeader:
            if case .completedHeader = rhs {
                return true
            }
            return false
        case let .completedRow(lhsIndex, lhsRow):
            if case let .completedRow(rhsIndex, rhsRow) = rhs, lhsIndex == rhsIndex, lhsRow == rhsRow {
                return true
            }
            return false
        case .empty:
            if case .empty = rhs {
                return true
            }
            return false
        case let .deleteSelected(lhsCount):
            if case let .deleteSelected(rhsCount) = rhs, lhsCount == rhsCount {
                return true
            }
            return false
        case .clearCompleted:
            if case .clearCompleted = rhs {
                return true
            }
            return false
        case .storageSettings:
            if case .storageSettings = rhs {
                return true
            }
            return false
        }
    }

    static func <(lhs: DownloadsListEntry, rhs: DownloadsListEntry) -> Bool {
        return lhs.sortKey < rhs.sortKey
    }

    func item(presentationData: ItemListPresentationData, arguments: Any) -> ListViewItem {
        let arguments = arguments as! DownloadsListControllerArguments
        switch self {
        case .inProgressHeader:
            return ItemListSectionHeaderItem(presentationData: presentationData, text: "正在下载", sectionId: self.section)
        case .pauseAll:
            return ItemListActionItem(presentationData: presentationData, systemStyle: .glass, title: "全部暂停", kind: .generic, alignment: .natural, sectionId: self.section, style: .blocks, action: {
                arguments.pauseAll()
            })
        case .resumeAll:
            return ItemListActionItem(presentationData: presentationData, systemStyle: .glass, title: "全部下载", kind: .generic, alignment: .natural, sectionId: self.section, style: .blocks, action: {
                arguments.resumeAll()
            })
        case let .inProgressRow(_, row):
            if row.isSelecting {
                return DownloadsListRowItem(presentationData: presentationData, icon: row.iconKind.icon, title: row.title, detail: row.detail, status: row.status, progress: row.progress, isSelected: row.isSelected, sectionId: self.section, action: {
                    arguments.toggleSelection(DownloadsListSelectionKey(messageId: row.messageId, resourceId: row.resourceId, isCompleted: false))
                }, longPressAction: nil)
            }
            return DownloadsListRowItem(presentationData: presentationData, icon: row.iconKind.icon, title: row.title, detail: row.detail, status: row.status, progress: row.progress, isSelected: nil, sectionId: self.section, action: {
                arguments.playMessage(row.messageId)
            }, longPressAction: {
                arguments.longPressInProgress(row.messageId, row.resourceId, row.title, row.isPaused)
            })
        case let .completedRow(_, row):
            if row.isSelecting {
                return DownloadsListRowItem(presentationData: presentationData, icon: row.iconKind.icon, title: row.title, detail: row.detail, status: row.status, progress: row.progress, isSelected: row.isSelected, sectionId: self.section, action: {
                    arguments.toggleSelection(DownloadsListSelectionKey(messageId: row.messageId, resourceId: row.resourceId, isCompleted: true))
                }, longPressAction: nil)
            }
            return DownloadsListRowItem(presentationData: presentationData, icon: row.iconKind.icon, title: row.title, detail: row.detail, status: row.status, progress: row.progress, isSelected: nil, sectionId: self.section, action: {
                arguments.playMessage(row.messageId)
            }, longPressAction: {
                arguments.longPressCompleted(row.messageId, row.resourceId, row.title)
            })
        case .completedHeader:
            return ItemListSectionHeaderItem(presentationData: presentationData, text: "已完成", sectionId: self.section)
        case .empty:
            return ItemListTextItem(presentationData: presentationData, text: .plain("暂无下载记录。在聊天里打开视频，点左下角的下载按钮开始下载，进度和已完成的文件都会显示在这里。"), sectionId: self.section)
        case let .deleteSelected(count):
            return ItemListActionItem(presentationData: presentationData, systemStyle: .glass, title: "删除所选（\(count)）", kind: .destructive, alignment: .natural, sectionId: self.section, style: .blocks, action: {
                arguments.deleteSelected()
            })
        case .clearCompleted:
            return ItemListActionItem(presentationData: presentationData, systemStyle: .glass, title: "清空已完成列表", kind: .destructive, alignment: .natural, sectionId: self.section, style: .blocks, action: {
                arguments.clearCompleted()
            })
        case .storageSettings:
            return ItemListDisclosureItem(presentationData: presentationData, systemStyle: .glass, icon: PresentationResourcesSettings.dataAndStorage, title: "下载与存储设置", label: "", sectionId: self.section, style: .blocks, action: {
                arguments.openStorageSettings()
            })
        }
    }
}

private func downloadsListRowTitle(message: EngineMessage) -> (title: String, iconKind: DownloadsListIconKind, size: Int64?) {
    for media in message.effectiveMedia {
        if let file = media as? TelegramMediaFile {
            if let fileName = file.fileName, !fileName.isEmpty {
                return (fileName, file.isVideo ? .video : .file, file.size)
            }
            if file.isVideo {
                return ("视频", .video, file.size)
            }
            if file.isVoice {
                return ("语音消息", .file, file.size)
            }
            if file.isMusic {
                return ("音频", .file, file.size)
            }
            return ("文件", .file, file.size)
        } else if media is TelegramMediaImage {
            return ("照片", .photo, nil)
        }
    }
    if !message.text.isEmpty {
        return (message.text, .file, nil)
    }
    return ("下载", .file, nil)
}

private func downloadsListPeerTitle(message: EngineMessage, presentationData: PresentationData) -> String {
    if let peer = message.enginePeers[message.id.peerId] {
        return peer.displayTitle(strings: presentationData.strings, displayOrder: presentationData.nameDisplayOrder)
    }
    return ""
}

private struct DownloadsListInProgressItem {
    let message: EngineMessage
    let resourceId: String
    let size: Int64?
    let progress: Float?
    let isPaused: Bool
}

public func downloadsListController(context: AccountContext) -> ViewController {
    var openMessageImpl: ((EngineMessage.Id) -> Void)?
    var playMessageImpl: ((EngineMessage.Id) -> Void)?
    var longPressCompletedImpl: ((EngineMessage.Id, String, String) -> Void)?
    var longPressInProgressImpl: ((EngineMessage.Id, String, String, Bool) -> Void)?
    var deleteSelectedImpl: (() -> Void)?
    var toggleSelectingImpl: (() -> Void)?
    var clearCompletedImpl: (() -> Void)?
    var openStorageSettingsImpl: (() -> Void)?

    let stateValue = Atomic(value: DownloadsListControllerState())
    let statePromise = ValuePromise<DownloadsListControllerState>(stateValue.with { $0 })
    let updateState: ((DownloadsListControllerState) -> DownloadsListControllerState) -> Void = { f in
        var changed = false
        let value = stateValue.modify { current in
            let updated = f(current)
            if updated != current {
                changed = true
            }
            return updated
        }
        if changed {
            statePromise.set(value)
        }
    }

    // Latest in-progress downloads (resourceId + paused flag), kept for the
    // 全部暂停 / 全部下载 actions; updated on every list emission.
    let inProgressValue = Atomic(value: [(resourceId: String, isPaused: Bool)]())

    let arguments = DownloadsListControllerArguments(
        openMessage: { messageId in
            openMessageImpl?(messageId)
        },
        playMessage: { messageId in
            playMessageImpl?(messageId)
        },
        longPressCompleted: { messageId, resourceId, title in
            longPressCompletedImpl?(messageId, resourceId, title)
        },
        longPressInProgress: { messageId, resourceId, title, isPaused in
            longPressInProgressImpl?(messageId, resourceId, title, isPaused)
        },
        toggleSelection: { key in
            updateState { state in
                var state = state
                if state.selected.contains(key) {
                    state.selected.remove(key)
                } else {
                    state.selected.insert(key)
                }
                return state
            }
        },
        pauseAll: {
            for item in inProgressValue.with({ $0 }) where !item.isPaused {
                context.fetchManager.toggleInteractiveFetchPaused(resourceId: item.resourceId, isPaused: true)
            }
        },
        resumeAll: {
            for item in inProgressValue.with({ $0 }) where item.isPaused {
                context.fetchManager.toggleInteractiveFetchPaused(resourceId: item.resourceId, isPaused: false)
            }
        },
        deleteSelected: {
            deleteSelectedImpl?()
        },
        clearCompleted: {
            clearCompletedImpl?()
        },
        openStorageSettings: {
            openStorageSettingsImpl?()
        }
    )

    let entriesSummary: Signal<[FetchManagerEntrySummary], NoError>
    if let fetchManager = context.fetchManager as? FetchManagerImpl {
        entriesSummary = fetchManager.entriesSummary
    } else {
        entriesSummary = .single([])
    }

    let inProgressItems: Signal<[DownloadsListInProgressItem], NoError> = entriesSummary
    |> mapToSignal { entries -> Signal<[DownloadsListInProgressItem], NoError> in
        var itemSignals: [Signal<DownloadsListInProgressItem?, NoError>] = []
        for entry in entries {
            guard case let .messageId(messageId) = entry.id.locationKey else {
                continue
            }
            let resourceId = entry.resourceReference.resource.id
            let isPaused = entry.isPaused
            itemSignals.append(context.engine.data.get(TelegramEngine.EngineData.Item.Messages.Message(id: messageId))
            |> mapToSignal { message -> Signal<DownloadsListInProgressItem?, NoError> in
                guard let message else {
                    return .single(nil)
                }
                let size = findMediaResourceById(message: message, resourceId: resourceId)?.size ?? downloadsListRowTitle(message: message).size
                return context.engine.resources.status(id: EngineMediaResource.Id(resourceId.stringRepresentation), resourceSize: size ?? 0)
                |> map { status -> DownloadsListInProgressItem? in
                    var progress: Float?
                    switch status {
                    case let .Fetching(_, value), let .Paused(value), let .Remote(value):
                        progress = value
                    case .Local:
                        progress = 1.0
                    }
                    return DownloadsListInProgressItem(message: message, resourceId: resourceId.stringRepresentation, size: size, progress: progress, isPaused: isPaused)
                }
            })
        }
        if itemSignals.isEmpty {
            return .single([])
        }
        return combineLatest(queue: .mainQueue(), itemSignals)
        |> map { items -> [DownloadsListInProgressItem] in
            var seenMessageIds = Set<EngineMessage.Id>()
            var result: [DownloadsListInProgressItem] = []
            for item in items {
                guard let item, !seenMessageIds.contains(item.message.id) else {
                    continue
                }
                seenMessageIds.insert(item.message.id)
                result.append(item)
            }
            return result
        }
    }

    let signal = combineLatest(queue: .mainQueue(),
        context.sharedContext.presentationData,
        inProgressItems,
        context.engine.resources.recentDownloads(),
        statePromise.get()
    )
    |> deliverOnMainQueue
    |> map { presentationData, inProgress, completed, state -> (ItemListControllerState, (ItemListNodeState, Any)) in
        var presentationData = presentationData
        let updatedTheme = presentationData.theme.withModalBlocksBackground()
        presentationData = presentationData.withUpdated(theme: updatedTheme)

        let sizeFormatting = DataSizeStringFormatting(presentationData: presentationData)
        var entries: [DownloadsListEntry] = []

        let _ = inProgressValue.modify { _ in
            return inProgress.map { (resourceId: $0.resourceId, isPaused: $0.isPaused) }
        }

        if !inProgress.isEmpty {
            entries.append(.inProgressHeader)
            if !state.isSelecting {
                if inProgress.contains(where: { !$0.isPaused }) {
                    entries.append(.pauseAll)
                }
                if inProgress.contains(where: { $0.isPaused }) {
                    entries.append(.resumeAll)
                }
            }
            for (index, item) in inProgress.enumerated() {
                let (title, iconKind, _) = downloadsListRowTitle(message: item.message)
                var detail = downloadsListPeerTitle(message: item.message, presentationData: presentationData)
                if item.isPaused {
                    detail = detail.isEmpty ? "已暂停" : "\(detail) · 已暂停"
                }
                var status = ""
                if let progress = item.progress {
                    status = "\(Int((max(0.0, min(1.0, progress)) * 100.0).rounded()))%"
                }
                if let size = item.size, size > 0 {
                    let sizeText = dataSizeString(size, compact: true, formatting: sizeFormatting)
                    status = status.isEmpty ? sizeText : "\(status) · \(sizeText)"
                }
                let isSelected = state.selected.contains(DownloadsListSelectionKey(messageId: item.message.id, resourceId: item.resourceId, isCompleted: false))
                entries.append(.inProgressRow(index: index, row: DownloadsListRowData(messageId: item.message.id, resourceId: item.resourceId, title: title, detail: detail, status: status, progress: item.progress.map { max(0.0, min(1.0, $0)) } ?? 0.0, iconKind: iconKind, isSelecting: state.isSelecting, isSelected: isSelected, isPaused: item.isPaused)))
            }
        }

        let inProgressMessageIds = Set(inProgress.map { $0.message.id })
        let completedItems = completed.filter { !inProgressMessageIds.contains($0.message.id) }
        if !completedItems.isEmpty {
            entries.append(.completedHeader)
            let dateFormatter = DateFormatter()
            dateFormatter.dateStyle = .medium
            dateFormatter.timeStyle = .short
            for (index, item) in completedItems.enumerated() {
                let message = EngineMessage(item.message)
                let (title, iconKind, _) = downloadsListRowTitle(message: message)
                var detail = downloadsListPeerTitle(message: message, presentationData: presentationData)
                let dateText = dateFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(item.timestamp)))
                detail = detail.isEmpty ? dateText : "\(detail) · \(dateText)"
                let status = item.size > 0 ? dataSizeString(item.size, compact: true, formatting: sizeFormatting) : ""
                let isSelected = state.selected.contains(DownloadsListSelectionKey(messageId: message.id, resourceId: item.resourceId, isCompleted: true))
                entries.append(.completedRow(index: index, row: DownloadsListRowData(messageId: message.id, resourceId: item.resourceId, title: title, detail: detail, status: status, progress: nil, iconKind: iconKind, isSelecting: state.isSelecting, isSelected: isSelected, isPaused: false)))
            }
            entries.append(.clearCompleted)
        }

        if inProgress.isEmpty && completedItems.isEmpty {
            entries.append(.empty)
        }
        if state.isSelecting && !state.selected.isEmpty {
            entries.append(.deleteSelected(count: state.selected.count))
        }
        entries.append(.storageSettings)

        let rightNavigationButton: ItemListNavigationButton?
        if state.isSelecting {
            rightNavigationButton = ItemListNavigationButton(content: .text("完成"), style: .bold, enabled: true, action: {
                toggleSelectingImpl?()
            })
        } else if !inProgress.isEmpty || !completedItems.isEmpty {
            rightNavigationButton = ItemListNavigationButton(content: .text("选择"), style: .regular, enabled: true, action: {
                toggleSelectingImpl?()
            })
        } else {
            rightNavigationButton = nil
        }

        let controllerState = ItemListControllerState(presentationData: ItemListPresentationData(presentationData), title: .text("下载"), leftNavigationButton: nil, rightNavigationButton: rightNavigationButton, backNavigationButton: ItemListBackButton(title: presentationData.strings.Common_Back))
        let listState = ItemListNodeState(presentationData: ItemListPresentationData(presentationData), entries: entries, style: .blocks, animateChanges: true)
        return (controllerState, (listState, arguments))
    }

    let controller = ItemListController(context: context, state: signal)

    let _ = context.engine.resources.markAllRecentDownloadsAsSeen().startStandalone()

    let deleteDownloads: ([DownloadsListSelectionKey]) -> Void = { items in
        if items.isEmpty {
            return
        }
        for item in items where !item.isCompleted {
            context.fetchManager.cancelInteractiveFetches(resourceId: item.resourceId)
            context.engine.resources.cancelInteractiveResourceFetch(id: EngineMediaResource.Id(item.resourceId))
        }
        let _ = context.engine.resources.removeCachedResources(ids: items.map { EngineMediaResource.Id($0.resourceId) }, force: true, notify: true).startStandalone()
        let completedItems = items.filter { $0.isCompleted }
        if !completedItems.isEmpty {
            let _ = context.engine.resources.removeRecentDownloads(items: completedItems.map { (messageId: $0.messageId, resourceId: $0.resourceId) }).startStandalone()
        }
    }

    toggleSelectingImpl = {
        updateState { state in
            var state = state
            state.isSelecting = !state.isSelecting
            state.selected = []
            return state
        }
    }

    openMessageImpl = { [weak controller] messageId in
        guard let controller, let navigationController = controller.navigationController as? NavigationController else {
            return
        }
        let _ = (context.engine.data.get(TelegramEngine.EngineData.Item.Peer.Peer(id: messageId.peerId))
        |> deliverOnMainQueue).startStandalone(next: { peer in
            guard let peer else {
                return
            }
            context.sharedContext.navigateToChatController(NavigateToChatControllerParams(navigationController: navigationController, context: context, chatLocation: .peer(peer), subject: .message(id: .id(messageId), highlight: ChatControllerSubject.MessageHighlight(quote: nil), timecode: nil, setupReply: false), keepStack: .always, useExisting: true))
        })
    }

    playMessageImpl = { [weak controller] messageId in
        guard let controller else {
            return
        }
        let _ = (context.engine.data.get(TelegramEngine.EngineData.Item.Messages.Message(id: messageId))
        |> deliverOnMainQueue).startStandalone(next: { message in
            guard let message else {
                openMessageImpl?(messageId)
                return
            }
            let hasGalleryMedia = message.effectiveMedia.contains(where: { media in
                if media is TelegramMediaImage {
                    return true
                }
                if let file = media as? TelegramMediaFile {
                    return file.isVideo || file.mimeType.hasPrefix("image/")
                }
                return false
            })
            guard hasGalleryMedia else {
                openMessageImpl?(messageId)
                return
            }
            let gallery = context.sharedContext.makeGalleryController(context: context, source: .standaloneMessage(message._asMessage(), nil), streamSingleVideo: true, isPreview: false)
            controller.present(gallery, in: .window(.root), with: GalleryControllerPresentationArguments(transitionArguments: { _, _ in
                return nil
            }))
        })
    }

    longPressCompletedImpl = { [weak controller] messageId, resourceId, title in
        guard let controller else {
            return
        }
        let _ = (context.engine.data.get(TelegramEngine.EngineData.Item.Messages.Message(id: messageId))
        |> deliverOnMainQueue).startStandalone(next: { message in
            let presentationData = context.sharedContext.currentPresentationData.with { $0 }
            var actions: [TextAlertAction] = []
            if let message {
                let rawMessage = message._asMessage()
                let isProtected = rawMessage.isCopyProtected() || rawMessage.containsSecretMedia || rawMessage.paidContent != nil
                var saveReference: AnyMediaReference?
                var savedText = presentationData.strings.Gallery_VideoSaved
                for media in message.effectiveMedia {
                    if let file = media as? TelegramMediaFile, file.isVideo || file.mimeType.hasPrefix("image/") {
                        saveReference = .message(message: MessageReference(rawMessage), media: file)
                        savedText = file.isVideo ? presentationData.strings.Gallery_VideoSaved : presentationData.strings.Gallery_ImageSaved
                        break
                    } else if let image = media as? TelegramMediaImage {
                        saveReference = .message(message: MessageReference(rawMessage), media: image)
                        savedText = presentationData.strings.Gallery_ImageSaved
                        break
                    }
                }
                if !isProtected, let saveReference {
                    actions.append(TextAlertAction(type: .genericAction, title: "保存到相册", action: { [weak controller] in
                        let _ = (SaveToCameraRoll.saveToCameraRoll(context: context, userLocation: .peer(messageId.peerId), mediaReference: saveReference)
                        |> deliverOnMainQueue).start(completed: {
                            controller?.present(UndoOverlayController(presentationData: presentationData, content: .mediaSaved(text: savedText), elevatedLayout: false, animateInAsReplacement: false, action: { _ in return false }), in: .window(.root))
                        })
                    }))
                }
            }
            actions.append(TextAlertAction(type: .destructiveAction, title: "删除", action: {
                controller.present(textAlertController(context: context, title: "删除这个文件？", text: "只删手机里的文件，频道里的原视频还在，以后可以重新下载。", actions: [
                    TextAlertAction(type: .genericAction, title: presentationData.strings.Common_Cancel, action: {}),
                    TextAlertAction(type: .destructiveAction, title: "删除", action: {
                        deleteDownloads([DownloadsListSelectionKey(messageId: messageId, resourceId: resourceId, isCompleted: true)])
                    })
                ]), in: .window(.root))
            }))
            actions.append(TextAlertAction(type: .genericAction, title: "回到频道视频位置", action: {
                openMessageImpl?(messageId)
            }))
            actions.append(TextAlertAction(type: .genericAction, title: presentationData.strings.Common_Cancel, action: {}))
            controller.present(textAlertController(context: context, title: nil, text: title, actions: actions), in: .window(.root))
        })
    }

    longPressInProgressImpl = { [weak controller] messageId, resourceId, title, isPaused in
        guard let controller else {
            return
        }
        let presentationData = context.sharedContext.currentPresentationData.with { $0 }
        let actions: [TextAlertAction] = [
            TextAlertAction(type: .genericAction, title: "播放", action: {
                playMessageImpl?(messageId)
            }),
            TextAlertAction(type: .genericAction, title: isPaused ? "恢复下载" : "暂停下载", action: {
                context.fetchManager.toggleInteractiveFetchPaused(resourceId: resourceId, isPaused: !isPaused)
            }),
            TextAlertAction(type: .destructiveAction, title: "删除", action: {
                controller.present(textAlertController(context: context, title: "删除这个下载？", text: "会停止下载，并删掉已经下载的部分。频道里的原视频还在，以后可以重新下载。", actions: [
                    TextAlertAction(type: .genericAction, title: presentationData.strings.Common_Cancel, action: {}),
                    TextAlertAction(type: .destructiveAction, title: "删除", action: {
                        deleteDownloads([DownloadsListSelectionKey(messageId: messageId, resourceId: resourceId, isCompleted: false)])
                    })
                ]), in: .window(.root))
            }),
            TextAlertAction(type: .genericAction, title: "回到频道视频位置", action: {
                openMessageImpl?(messageId)
            }),
            TextAlertAction(type: .genericAction, title: presentationData.strings.Common_Cancel, action: {})
        ]
        controller.present(textAlertController(context: context, title: nil, text: title, actions: actions), in: .window(.root))
    }

    deleteSelectedImpl = { [weak controller] in
        guard let controller else {
            return
        }
        let selected = stateValue.with { $0.selected }
        if selected.isEmpty {
            return
        }
        let presentationData = context.sharedContext.currentPresentationData.with { $0 }
        let hasInProgress = selected.contains(where: { !$0.isCompleted })
        let text = hasInProgress ? "只删手机里的文件，频道里的原视频还在，以后可以重新下载。还没下载完的会停止下载，并删掉已经下载的部分。" : "只删手机里的文件，频道里的原视频还在，以后可以重新下载。"
        controller.present(textAlertController(context: context, title: "删除所选的 \(selected.count) 个？", text: text, actions: [
            TextAlertAction(type: .genericAction, title: presentationData.strings.Common_Cancel, action: {}),
            TextAlertAction(type: .destructiveAction, title: "删除", action: {
                deleteDownloads(Array(selected))
                updateState { state in
                    var state = state
                    state.isSelecting = false
                    state.selected = []
                    return state
                }
            })
        ]), in: .window(.root))
    }

    clearCompletedImpl = { [weak controller] in
        guard let controller else {
            return
        }
        let presentationData = context.sharedContext.currentPresentationData.with { $0 }
        controller.present(textAlertController(context: context, title: "清空已完成列表？", text: "只清掉这里的记录，不会删除已下载的文件，也不会影响正在下载的任务。", actions: [
            TextAlertAction(type: .genericAction, title: presentationData.strings.Common_Cancel, action: {}),
            TextAlertAction(type: .destructiveAction, title: "清空", action: {
                let _ = context.engine.resources.clearRecentDownloads().startStandalone()
            })
        ]), in: .window(.root))
    }

    openStorageSettingsImpl = { [weak controller] in
        controller?.push(dataAndStorageController(context: context))
    }

    return controller
}

/// One download row, laid out in separate lines so nothing overlaps:
/// title, then (in progress only) a progress bar under the title, then the
/// status line (percent · size) and the detail line (peer / date).
/// `ItemListDisclosureItem` cannot be used here: its `.detailText` label and
/// `additionalDetailLabel` are both placed directly under the title, so the
/// percent/size text and the peer name were drawn on top of each other.
private final class DownloadsListRowItem: ListViewItem, ItemListItem {
    let presentationData: ItemListPresentationData
    let icon: UIImage?
    let title: String
    let detail: String
    let status: String
    let progress: Float?
    /// nil when not in selection mode (show the disclosure arrow); otherwise
    /// whether this row is checked.
    let isSelected: Bool?
    let sectionId: ItemListSectionId
    let action: () -> Void
    let longPressAction: (() -> Void)?
    var suppressNextSelection = false

    init(presentationData: ItemListPresentationData, icon: UIImage?, title: String, detail: String, status: String, progress: Float?, isSelected: Bool?, sectionId: ItemListSectionId, action: @escaping () -> Void, longPressAction: (() -> Void)?) {
        self.presentationData = presentationData
        self.icon = icon
        self.title = title
        self.detail = detail
        self.status = status
        self.progress = progress
        self.isSelected = isSelected
        self.sectionId = sectionId
        self.action = action
        self.longPressAction = longPressAction
    }

    func nodeConfiguredForParams(async: @escaping (@escaping () -> Void) -> Void, params: ListViewItemLayoutParams, synchronousLoads: Bool, neighbors: ListViewItemNeighbors, completion: @escaping (ListViewItemNode, @escaping () -> (Signal<Void, NoError>?, (ListViewItemApply) -> Void)) -> Void) {
        async {
            let node = DownloadsListRowItemNode()
            let (layout, apply) = node.asyncLayout()(self, params, itemListNeighbors(item: self, topFacet: neighbors.previous?.base(ItemListNeighborFacet.self), bottomFacet: neighbors.next?.base(ItemListNeighborFacet.self)))
            node.contentSize = layout.contentSize
            node.insets = layout.insets
            Queue.mainQueue().async {
                completion(node, {
                    return (nil, { _ in apply() })
                })
            }
        }
    }

    func updateNode(async: @escaping (@escaping () -> Void) -> Void, node: @escaping () -> ListViewItemNode, params: ListViewItemLayoutParams, neighbors: ListViewItemNeighbors, animation: ListViewItemUpdateAnimation, completion: @escaping (ListViewItemNodeLayout, @escaping (ListViewItemApply) -> Void) -> Void) {
        Queue.mainQueue().async {
            if let nodeValue = node() as? DownloadsListRowItemNode {
                let makeLayout = nodeValue.asyncLayout()
                async {
                    let (layout, apply) = makeLayout(self, params, itemListNeighbors(item: self, topFacet: neighbors.previous?.base(ItemListNeighborFacet.self), bottomFacet: neighbors.next?.base(ItemListNeighborFacet.self)))
                    Queue.mainQueue().async {
                        completion(layout, { _ in
                            apply()
                        })
                    }
                }
            }
        }
    }

    var selectable: Bool = true

    func selected(listView: ListView) {
        listView.clearHighlightAnimated(true)
        if self.suppressNextSelection {
            self.suppressNextSelection = false
            return
        }
        self.action()
    }
}

private final class DownloadsListRowItemNode: ListViewItemNode, ItemListItemNode {
    private let backgroundNode: ASDisplayNode
    private let topStripeNode: ASDisplayNode
    private let bottomStripeNode: ASDisplayNode
    private let highlightedBackgroundNode: ASDisplayNode
    private let maskNode: ASImageNode
    private let activateArea: AccessibilityAreaNode

    private let iconNode: ASImageNode
    private let titleNode: TextNode
    private let statusNode: TextNode
    private let detailNode: TextNode
    private let progressTrackNode: ASDisplayNode
    private let progressFillNode: ASDisplayNode
    private let arrowNode: ASImageNode
    private let selectionNode: TextNode

    private var item: DownloadsListRowItem?

    var tag: ItemListItemTag? {
        return self.item?.tag
    }

    override var canBeSelected: Bool {
        return self.item != nil
    }

    init() {
        self.backgroundNode = ASDisplayNode()
        self.backgroundNode.isLayerBacked = true

        self.topStripeNode = ASDisplayNode()
        self.topStripeNode.isLayerBacked = true

        self.bottomStripeNode = ASDisplayNode()
        self.bottomStripeNode.isLayerBacked = true

        self.highlightedBackgroundNode = ASDisplayNode()
        self.highlightedBackgroundNode.isLayerBacked = true

        self.maskNode = ASImageNode()
        self.maskNode.isUserInteractionEnabled = false

        self.activateArea = AccessibilityAreaNode()

        self.iconNode = ASImageNode()
        self.iconNode.isLayerBacked = true
        self.iconNode.displaysAsynchronously = false

        self.titleNode = TextNode()
        self.titleNode.isUserInteractionEnabled = false
        self.titleNode.contentMode = .left
        self.titleNode.contentsScale = UIScreen.main.scale

        self.statusNode = TextNode()
        self.statusNode.isUserInteractionEnabled = false
        self.statusNode.contentMode = .left
        self.statusNode.contentsScale = UIScreen.main.scale

        self.detailNode = TextNode()
        self.detailNode.isUserInteractionEnabled = false
        self.detailNode.contentMode = .left
        self.detailNode.contentsScale = UIScreen.main.scale

        self.progressTrackNode = ASDisplayNode()
        self.progressTrackNode.isLayerBacked = true
        self.progressTrackNode.cornerRadius = 2.0
        self.progressTrackNode.clipsToBounds = true

        self.progressFillNode = ASDisplayNode()
        self.progressFillNode.isLayerBacked = true
        self.progressFillNode.cornerRadius = 2.0
        self.progressFillNode.clipsToBounds = true

        self.arrowNode = ASImageNode()
        self.arrowNode.displayWithoutProcessing = true
        self.arrowNode.displaysAsynchronously = false
        self.arrowNode.isLayerBacked = true

        self.selectionNode = TextNode()
        self.selectionNode.isUserInteractionEnabled = false
        self.selectionNode.contentMode = .center
        self.selectionNode.contentsScale = UIScreen.main.scale

        super.init(layerBacked: false)

        self.addSubnode(self.iconNode)
        self.addSubnode(self.titleNode)
        self.addSubnode(self.progressTrackNode)
        self.addSubnode(self.progressFillNode)
        self.addSubnode(self.statusNode)
        self.addSubnode(self.detailNode)
        self.addSubnode(self.arrowNode)
        self.addSubnode(self.selectionNode)
        self.addSubnode(self.activateArea)

        self.activateArea.activate = { [weak self] in
            self?.item?.action()
            return true
        }
    }

    override func didLoad() {
        super.didLoad()
        let gesture = UILongPressGestureRecognizer(target: self, action: #selector(self.longPressGesture(_:)))
        gesture.minimumPressDuration = 0.45
        self.view.addGestureRecognizer(gesture)
    }

    @objc private func longPressGesture(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began, let longPressAction = self.item?.longPressAction else {
            return
        }
        self.item?.suppressNextSelection = true
        longPressAction()
    }

    func asyncLayout() -> (_ item: DownloadsListRowItem, _ params: ListViewItemLayoutParams, _ neighbors: ItemListNeighbors) -> (ListViewItemNodeLayout, () -> Void) {
        let makeTitleLayout = TextNode.asyncLayout(self.titleNode)
        let makeSelectionLayout = TextNode.asyncLayout(self.selectionNode)
        let makeStatusLayout = TextNode.asyncLayout(self.statusNode)
        let makeDetailLayout = TextNode.asyncLayout(self.detailNode)
        let currentItem = self.item

        return { [weak self] item, params, neighbors in
            let theme = item.presentationData.theme
            let leftInset: CGFloat = params.leftInset + 16.0 + 43.0
            let rightInset: CGFloat = params.rightInset + 34.0
            let contentWidth = max(0.0, params.width - leftInset - rightInset)

            let titleFont = Font.regular(item.presentationData.fontSize.itemListBaseFontSize)
            let detailFont = Font.regular(floor(item.presentationData.fontSize.itemListBaseFontSize * 15.0 / 17.0))

            let (titleLayout, titleApply) = makeTitleLayout(TextNodeLayoutArguments(attributedString: NSAttributedString(string: item.title, font: titleFont, textColor: theme.list.itemPrimaryTextColor), backgroundColor: nil, maximumNumberOfLines: 1, truncationType: .end, constrainedSize: CGSize(width: contentWidth, height: CGFloat.greatestFiniteMagnitude), alignment: .natural, cutout: nil, insets: UIEdgeInsets()))
            let (statusLayout, statusApply) = makeStatusLayout(TextNodeLayoutArguments(attributedString: NSAttributedString(string: item.status, font: detailFont, textColor: theme.list.itemSecondaryTextColor), backgroundColor: nil, maximumNumberOfLines: 1, truncationType: .end, constrainedSize: CGSize(width: contentWidth, height: CGFloat.greatestFiniteMagnitude), alignment: .natural, cutout: nil, insets: UIEdgeInsets()))
            let (detailLayout, detailApply) = makeDetailLayout(TextNodeLayoutArguments(attributedString: NSAttributedString(string: item.detail, font: detailFont, textColor: theme.list.itemSecondaryTextColor), backgroundColor: nil, maximumNumberOfLines: 1, truncationType: .end, constrainedSize: CGSize(width: contentWidth, height: CGFloat.greatestFiniteMagnitude), alignment: .natural, cutout: nil, insets: UIEdgeInsets()))

            let selectionText: String
            let selectionColor: UIColor
            if let isSelected = item.isSelected {
                selectionText = isSelected ? "✓" : "○"
                selectionColor = isSelected ? theme.list.itemAccentColor : theme.list.itemSecondaryTextColor
            } else {
                selectionText = ""
                selectionColor = theme.list.itemSecondaryTextColor
            }
            let (selectionLayout, selectionApply) = makeSelectionLayout(TextNodeLayoutArguments(attributedString: NSAttributedString(string: selectionText, font: Font.semibold(20.0), textColor: selectionColor), backgroundColor: nil, maximumNumberOfLines: 1, truncationType: .end, constrainedSize: CGSize(width: 34.0, height: CGFloat.greatestFiniteMagnitude), alignment: .center, cutout: nil, insets: UIEdgeInsets()))

            let verticalInset: CGFloat = 12.0
            let progressBarHeight: CGFloat = 4.0
            var height = verticalInset * 2.0 + titleLayout.size.height
            if item.progress != nil {
                height += 8.0 + progressBarHeight
            }
            if !item.status.isEmpty {
                height += 6.0 + statusLayout.size.height
            }
            if !item.detail.isEmpty {
                height += 2.0 + detailLayout.size.height
            }

            let separatorHeight = UIScreenPixel
            let insets = itemListNeighborsGroupedInsets(neighbors, params)
            let contentSize = CGSize(width: params.width, height: height)
            let layout = ListViewItemNodeLayout(contentSize: contentSize, insets: insets)

            var updateArrowImage: UIImage?
            var updateIcon = false
            if currentItem?.presentationData.theme !== theme {
                updateArrowImage = PresentationResourcesItemList.disclosureArrowImage(theme)
            }
            if currentItem?.icon != item.icon {
                updateIcon = true
            }

            return (layout, { [weak self] in
                guard let strongSelf = self else {
                    return
                }
                strongSelf.item = item

                strongSelf.activateArea.frame = CGRect(origin: CGPoint(x: params.leftInset, y: 0.0), size: CGSize(width: params.width - params.leftInset - params.rightInset, height: contentSize.height))
                strongSelf.activateArea.accessibilityLabel = item.title
                strongSelf.activateArea.accessibilityValue = item.status.isEmpty ? item.detail : item.status
                strongSelf.activateArea.accessibilityTraits = [.button]

                strongSelf.topStripeNode.backgroundColor = theme.list.itemBlocksSeparatorColor
                strongSelf.bottomStripeNode.backgroundColor = theme.list.itemBlocksSeparatorColor
                strongSelf.backgroundNode.backgroundColor = theme.list.itemBlocksBackgroundColor
                strongSelf.highlightedBackgroundNode.backgroundColor = theme.list.itemHighlightedBackgroundColor

                let _ = titleApply()
                let _ = statusApply()
                let _ = detailApply()
                let _ = selectionApply()

                if strongSelf.backgroundNode.supernode == nil {
                    strongSelf.insertSubnode(strongSelf.backgroundNode, at: 0)
                }
                if strongSelf.topStripeNode.supernode == nil {
                    strongSelf.insertSubnode(strongSelf.topStripeNode, at: 1)
                }
                if strongSelf.bottomStripeNode.supernode == nil {
                    strongSelf.insertSubnode(strongSelf.bottomStripeNode, at: 2)
                }
                if strongSelf.maskNode.supernode == nil {
                    strongSelf.insertSubnode(strongSelf.maskNode, at: 3)
                }
                let hasCorners = itemListHasRoundedBlockLayout(params)
                var hasTopCorners = false
                var hasBottomCorners = false
                switch neighbors.top {
                case .sameSection(false):
                    strongSelf.topStripeNode.isHidden = true
                default:
                    hasTopCorners = true
                    strongSelf.topStripeNode.isHidden = hasCorners
                }
                let bottomStripeInset: CGFloat
                switch neighbors.bottom {
                case .sameSection(false):
                    bottomStripeInset = leftInset
                    strongSelf.bottomStripeNode.isHidden = false
                default:
                    bottomStripeInset = 0.0
                    hasBottomCorners = true
                    strongSelf.bottomStripeNode.isHidden = hasCorners
                }
                strongSelf.maskNode.image = hasCorners ? PresentationResourcesItemList.cornersImage(theme, top: hasTopCorners, bottom: hasBottomCorners, glass: true) : nil
                strongSelf.backgroundNode.frame = CGRect(origin: CGPoint(x: 0.0, y: -min(insets.top, separatorHeight)), size: CGSize(width: params.width, height: contentSize.height + min(insets.top, separatorHeight) + min(insets.bottom, separatorHeight)))
                strongSelf.maskNode.frame = strongSelf.backgroundNode.frame.inset(by: UIEdgeInsets(top: 0.0, left: params.leftInset, bottom: 0.0, right: params.rightInset))
                strongSelf.topStripeNode.frame = CGRect(origin: CGPoint(x: 0.0, y: -min(insets.top, separatorHeight)), size: CGSize(width: params.width, height: separatorHeight))
                strongSelf.bottomStripeNode.frame = CGRect(origin: CGPoint(x: bottomStripeInset, y: contentSize.height - separatorHeight), size: CGSize(width: params.width - bottomStripeInset - params.rightInset - 16.0, height: separatorHeight))

                if let icon = item.icon {
                    strongSelf.iconNode.isHidden = false
                    if updateIcon {
                        strongSelf.iconNode.image = icon
                    }
                    strongSelf.iconNode.frame = CGRect(origin: CGPoint(x: params.leftInset + floor((leftInset - params.leftInset - icon.size.width) / 2.0), y: floor((contentSize.height - icon.size.height) / 2.0)), size: icon.size)
                } else {
                    strongSelf.iconNode.isHidden = true
                }

                var y = verticalInset
                strongSelf.titleNode.frame = CGRect(origin: CGPoint(x: leftInset, y: y), size: titleLayout.size)
                y += titleLayout.size.height

                if let progress = item.progress {
                    y += 8.0
                    strongSelf.progressTrackNode.isHidden = false
                    strongSelf.progressFillNode.isHidden = false
                    strongSelf.progressTrackNode.backgroundColor = theme.list.itemSecondaryTextColor.withAlphaComponent(0.25)
                    strongSelf.progressFillNode.backgroundColor = theme.list.itemAccentColor
                    strongSelf.progressTrackNode.frame = CGRect(x: leftInset, y: y, width: contentWidth, height: progressBarHeight)
                    let fillWidth = floor(contentWidth * CGFloat(max(0.0, min(1.0, progress))))
                    strongSelf.progressFillNode.frame = CGRect(x: leftInset, y: y, width: fillWidth, height: progressBarHeight)
                    y += progressBarHeight
                } else {
                    strongSelf.progressTrackNode.isHidden = true
                    strongSelf.progressFillNode.isHidden = true
                }

                if !item.status.isEmpty {
                    y += 6.0
                    strongSelf.statusNode.isHidden = false
                    strongSelf.statusNode.frame = CGRect(origin: CGPoint(x: leftInset, y: y), size: statusLayout.size)
                    y += statusLayout.size.height
                } else {
                    strongSelf.statusNode.isHidden = true
                }

                if !item.detail.isEmpty {
                    y += 2.0
                    strongSelf.detailNode.isHidden = false
                    strongSelf.detailNode.frame = CGRect(origin: CGPoint(x: leftInset, y: y), size: detailLayout.size)
                } else {
                    strongSelf.detailNode.isHidden = true
                }

                if let updateArrowImage = updateArrowImage {
                    strongSelf.arrowNode.image = updateArrowImage
                }
                if item.isSelected != nil {
                    strongSelf.arrowNode.isHidden = true
                    strongSelf.selectionNode.isHidden = false
                    strongSelf.selectionNode.frame = CGRect(origin: CGPoint(x: params.width - params.rightInset - 34.0, y: floorToScreenPixels((contentSize.height - selectionLayout.size.height) / 2.0)), size: CGSize(width: 34.0, height: selectionLayout.size.height))
                } else {
                    strongSelf.arrowNode.isHidden = false
                    strongSelf.selectionNode.isHidden = true
                    if let arrowImage = strongSelf.arrowNode.image {
                        strongSelf.arrowNode.frame = CGRect(origin: CGPoint(x: params.width - params.rightInset - 7.0 - arrowImage.size.width, y: floorToScreenPixels((contentSize.height - arrowImage.size.height) / 2.0)), size: arrowImage.size)
                    }
                }

                strongSelf.highlightedBackgroundNode.frame = CGRect(origin: CGPoint(x: 0.0, y: -UIScreenPixel), size: CGSize(width: params.width, height: contentSize.height + UIScreenPixel))
            })
        }
    }

    override func setHighlighted(_ highlighted: Bool, at point: CGPoint, animated: Bool) {
        super.setHighlighted(highlighted, at: point, animated: animated)
        if highlighted {
            self.highlightedBackgroundNode.alpha = 1.0
            if self.highlightedBackgroundNode.supernode == nil {
                var anchorNode: ASDisplayNode?
                if self.bottomStripeNode.supernode != nil {
                    anchorNode = self.bottomStripeNode
                } else if self.topStripeNode.supernode != nil {
                    anchorNode = self.topStripeNode
                } else if self.backgroundNode.supernode != nil {
                    anchorNode = self.backgroundNode
                }
                if let anchorNode = anchorNode {
                    self.insertSubnode(self.highlightedBackgroundNode, aboveSubnode: anchorNode)
                } else {
                    self.addSubnode(self.highlightedBackgroundNode)
                }
            }
        } else {
            if self.highlightedBackgroundNode.supernode != nil {
                if animated {
                    self.highlightedBackgroundNode.layer.animateAlpha(from: self.highlightedBackgroundNode.alpha, to: 0.0, duration: 0.4, completion: { [weak self] completed in
                        if let strongSelf = self {
                            if completed {
                                strongSelf.highlightedBackgroundNode.removeFromSupernode()
                            }
                        }
                    })
                    self.highlightedBackgroundNode.alpha = 0.0
                } else {
                    self.highlightedBackgroundNode.removeFromSupernode()
                }
            }
        }
    }

    override func animateInsertion(_ currentTimestamp: Double, duration: Double, options: ListViewItemAnimationOptions) {
        self.layer.animateAlpha(from: 0.0, to: 1.0, duration: 0.4)
    }

    override func animateRemoved(_ currentTimestamp: Double, duration: Double) {
        self.layer.animateAlpha(from: 1.0, to: 0.0, duration: 0.15, removeOnCompletion: false)
    }
}
