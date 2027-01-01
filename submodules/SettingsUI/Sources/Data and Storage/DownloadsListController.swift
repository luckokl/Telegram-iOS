import Foundation
import UIKit
import Display
import SwiftSignalKit
import TelegramCore
import TelegramPresentationData
import ItemListUI
import PresentationDataUtils
import TelegramStringFormatting
import AccountContext
import FetchManagerImpl

/// Settings -> 下载: the real download list (the same data as the chat-list search Downloads pane):
/// in-progress fetches from `FetchManagerImpl.entriesSummary` with live progress, plus recently
/// completed downloads from `recentDownloadItems`. Tapping a row jumps to the message in its chat.

private final class DownloadsListControllerArguments {
    let openMessage: (EngineMessage.Id) -> Void
    let clearCompleted: () -> Void
    let openStorageSettings: () -> Void

    init(openMessage: @escaping (EngineMessage.Id) -> Void, clearCompleted: @escaping () -> Void, openStorageSettings: @escaping () -> Void) {
        self.openMessage = openMessage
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
    let title: String
    let detail: String
    let label: String
    let iconKind: DownloadsListIconKind
}

private enum DownloadsListEntryId: Equatable, Hashable {
    case index(Int)
    case row(String)
}

private enum DownloadsListEntry: ItemListNodeEntry {
    case inProgressHeader
    case inProgressRow(index: Int, row: DownloadsListRowData)
    case completedHeader
    case completedRow(index: Int, row: DownloadsListRowData)
    case empty
    case clearCompleted
    case storageSettings

    var section: ItemListSectionId {
        switch self {
        case .inProgressHeader, .inProgressRow:
            return DownloadsListSection.inProgress.rawValue
        case .completedHeader, .completedRow, .empty:
            return DownloadsListSection.completed.rawValue
        case .clearCompleted, .storageSettings:
            return DownloadsListSection.actions.rawValue
        }
    }

    var stableId: DownloadsListEntryId {
        switch self {
        case .inProgressHeader:
            return .index(0)
        case let .inProgressRow(_, row):
            return .row("inProgress-\(row.messageId.peerId.toInt64())-\(row.messageId.namespace)-\(row.messageId.id)")
        case .completedHeader:
            return .index(1)
        case let .completedRow(_, row):
            return .row("completed-\(row.messageId.peerId.toInt64())-\(row.messageId.namespace)-\(row.messageId.id)")
        case .empty:
            return .index(2)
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
        case let .inProgressRow(index, _):
            return (0, index + 1)
        case .completedHeader:
            return (1, 0)
        case let .completedRow(index, _):
            return (1, index + 1)
        case .empty:
            return (1, 1)
        case .clearCompleted:
            return (2, 0)
        case .storageSettings:
            return (2, 1)
        }
    }

    static func ==(lhs: DownloadsListEntry, rhs: DownloadsListEntry) -> Bool {
        switch lhs {
        case .inProgressHeader:
            if case .inProgressHeader = rhs {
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
        case let .inProgressRow(_, row), let .completedRow(_, row):
            return ItemListDisclosureItem(presentationData: presentationData, systemStyle: .glass, icon: row.iconKind.icon, title: row.title, label: row.label, labelStyle: .detailText, additionalDetailLabel: row.detail.isEmpty ? nil : row.detail, sectionId: self.section, style: .blocks, action: {
                arguments.openMessage(row.messageId)
            })
        case .completedHeader:
            return ItemListSectionHeaderItem(presentationData: presentationData, text: "已完成", sectionId: self.section)
        case .empty:
            return ItemListTextItem(presentationData: presentationData, text: .plain("暂无下载记录。在聊天里打开视频，点左下角的下载按钮开始下载，进度和已完成的文件都会显示在这里。"), sectionId: self.section)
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
    let size: Int64?
    let progress: Float?
    let isPaused: Bool
}

public func downloadsListController(context: AccountContext) -> ViewController {
    var openMessageImpl: ((EngineMessage.Id) -> Void)?
    var clearCompletedImpl: (() -> Void)?
    var openStorageSettingsImpl: (() -> Void)?

    let arguments = DownloadsListControllerArguments(
        openMessage: { messageId in
            openMessageImpl?(messageId)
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
                    return DownloadsListInProgressItem(message: message, size: size, progress: progress, isPaused: isPaused)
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
        recentDownloadItems(postbox: context.account.postbox)
    )
    |> deliverOnMainQueue
    |> map { presentationData, inProgress, completed -> (ItemListControllerState, (ItemListNodeState, Any)) in
        var presentationData = presentationData
        let updatedTheme = presentationData.theme.withModalBlocksBackground()
        presentationData = presentationData.withUpdated(theme: updatedTheme)

        let sizeFormatting = DataSizeStringFormatting(presentationData: presentationData)
        var entries: [DownloadsListEntry] = []

        if !inProgress.isEmpty {
            entries.append(.inProgressHeader)
            for (index, item) in inProgress.enumerated() {
                let (title, iconKind, _) = downloadsListRowTitle(message: item.message)
                var detail = downloadsListPeerTitle(message: item.message, presentationData: presentationData)
                if item.isPaused {
                    detail = detail.isEmpty ? "已暂停" : "\(detail) · 已暂停"
                }
                var label = ""
                if let progress = item.progress {
                    label = "\(Int((max(0.0, min(1.0, progress)) * 100.0).rounded()))%"
                }
                if let size = item.size, size > 0 {
                    let sizeText = dataSizeString(size, compact: true, formatting: sizeFormatting)
                    label = label.isEmpty ? sizeText : "\(label) · \(sizeText)"
                }
                entries.append(.inProgressRow(index: index, row: DownloadsListRowData(messageId: item.message.id, title: title, detail: detail, label: label, iconKind: iconKind)))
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
                let label = item.size > 0 ? dataSizeString(item.size, compact: true, formatting: sizeFormatting) : ""
                entries.append(.completedRow(index: index, row: DownloadsListRowData(messageId: message.id, title: title, detail: detail, label: label, iconKind: iconKind)))
            }
            entries.append(.clearCompleted)
        }

        if inProgress.isEmpty && completedItems.isEmpty {
            entries.append(.empty)
        }
        entries.append(.storageSettings)

        let controllerState = ItemListControllerState(presentationData: ItemListPresentationData(presentationData), title: .text("下载"), leftNavigationButton: nil, rightNavigationButton: nil, backNavigationButton: ItemListBackButton(title: presentationData.strings.Common_Back))
        let listState = ItemListNodeState(presentationData: ItemListPresentationData(presentationData), entries: entries, style: .blocks, animateChanges: true)
        return (controllerState, (listState, arguments))
    }

    let controller = ItemListController(context: context, state: signal)

    let _ = markAllRecentDownloadItemsAsSeen(postbox: context.account.postbox).startStandalone()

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

    clearCompletedImpl = { [weak controller] in
        guard let controller else {
            return
        }
        let presentationData = context.sharedContext.currentPresentationData.with { $0 }
        controller.present(textAlertController(context: context, title: "清空已完成列表？", text: "只清掉这里的记录，不会删除已下载的文件，也不会影响正在下载的任务。", actions: [
            TextAlertAction(type: .genericAction, title: presentationData.strings.Common_Cancel, action: {}),
            TextAlertAction(type: .destructiveAction, title: "清空", action: {
                let _ = clearRecentDownloadList(postbox: context.account.postbox).startStandalone()
            })
        ]), in: .window(.root))
    }

    openStorageSettingsImpl = { [weak controller] in
        controller?.push(dataAndStorageController(context: context))
    }

    return controller
}
