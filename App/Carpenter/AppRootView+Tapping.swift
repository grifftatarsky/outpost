import CarpenterApp
import CarpenterJoining
import CarpenterKit
import CarpenterUI
import Foundation
import SwiftUI

// MARK: Tapping two phones to swap codes

extension AppRootView {
    var tapToSwap: TapToSwap? {
        #if os(iOS)
            TappingCoordinator.canTap ? TapToSwap(start: { [self] in Task { await startTapping() } }) : nil
        #else
            nil
        #endif
    }

    #if os(iOS)
        func startTapping() async {
            let raw = await session.joinerCode(through: mailbox)
            guard let code = try? JoinerCode.decoded(from: raw) else { return }
            try? tapping.start(offering: code) { url in take(url) }
        }
    #endif
}
