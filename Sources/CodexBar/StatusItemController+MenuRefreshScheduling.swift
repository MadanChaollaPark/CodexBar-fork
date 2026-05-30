import AppKit
import CodexBarCore
import Foundation
import QuartzCore

extension StatusItemController {
    func performMenuMutationWithoutAnimation(_ updates: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        updates()
    }

    func deferSwitcherMenuRebuildIfStillVisible(_ menu: NSMenu, provider: UsageProvider?) {
        self.providerSwitcherUpdateToken &+= 1
        let updateToken = self.providerSwitcherUpdateToken
        self.scheduleOpenMenuRebuildIfStillVisible(
            menu,
            provider: provider,
            closeHostedSubviewMenusBeforeRebuild: true)
        { [weak self, weak menu] in
            guard let self, let menu else { return false }
            return self.providerSwitcherUpdateToken == updateToken &&
                self.openMenus[ObjectIdentifier(menu)] != nil
        }
    }

    func scheduleOpenMenuRebuildIfStillVisible(
        _ menu: NSMenu,
        provider: UsageProvider?,
        closeHostedSubviewMenusBeforeRebuild: Bool = false,
        beforeRebuild: (@MainActor () -> Bool)? = nil)
    {
        let key = ObjectIdentifier(menu)
        if closeHostedSubviewMenusBeforeRebuild {
            self.openMenuRebuildsClosingHostedSubviewMenus.insert(key)
        }
        let shouldCloseHostedSubviewMenus = self.openMenuRebuildsClosingHostedSubviewMenus.contains(key)
        self.openMenuRebuildTokenCounter &+= 1
        let rebuildToken = self.openMenuRebuildTokenCounter
        self.openMenuRebuildTokens[key] = rebuildToken
        self.openMenuRebuildTasks[key]?.cancel()
        self.openMenuRebuildTasks[key] = Task { @MainActor [weak self, weak menu] in
            guard let self, let menu else { return }
            #if DEBUG
            if let override = self._test_openMenuRefreshYieldOverride {
                await override()
            } else {
                await Task.yield()
            }
            #else
            await Task.yield()
            #endif
            guard !Task.isCancelled else { return }
            guard self.openMenuRebuildTokens[key] == rebuildToken else { return }
            defer {
                if self.openMenuRebuildTokens[key] == rebuildToken {
                    self.openMenuRebuildTasks.removeValue(forKey: key)
                    self.openMenuRebuildTokens.removeValue(forKey: key)
                    self.openMenuRebuildsClosingHostedSubviewMenus.remove(key)
                }
            }
            guard self.openMenus[key] != nil else { return }
            guard beforeRebuild?() ?? true else { return }
            if shouldCloseHostedSubviewMenus {
                self.closeHostedSubviewMenusForParentSwitch()
            }
            self.rebuildOpenMenuIfStillVisible(menu, provider: provider)
        }
    }

    func markOpenParentMenusDirtyDuringTracking(reason: String) {
        for menu in self.openMenus.values where !self.isHostedSubviewMenu(menu) {
            _ = self.deferOpenParentMenuMutationIfTracking(
                menu,
                provider: self.menuProvider(for: menu),
                reason: reason)
        }
    }

    @discardableResult
    func deferOpenParentMenuMutationIfTracking(
        _ menu: NSMenu,
        provider: UsageProvider?,
        reason: String)
        -> Bool
    {
        let key = ObjectIdentifier(menu)
        guard self.openMenus[key] != nil else { return false }
        guard !self.isHostedSubviewMenu(menu) else { return false }

        self.openMenuRebuildTasks.removeValue(forKey: key)?.cancel()
        self.openMenuRebuildTokens.removeValue(forKey: key)
        self.openMenuRebuildsClosingHostedSubviewMenus.remove(key)
        self.menuLogger.debug(
            "open parent menu mutation deferred until tracking ends",
            metadata: [
                "provider": provider?.rawValue ?? "overview",
                "reason": reason,
            ])
        return true
    }

    func deferRefreshStoreUntilMenuInteractionEnds(reason: String) {
        self.deferredMenuOpenRefreshPending = true
        self.menuLogger.debug(
            "menu-open refresh deferred until tracking ends",
            metadata: [
                "openMenus": "\(self.openMenus.count)",
                "reason": reason,
            ])
    }

    func deferOpenAIWebRefreshUntilMenuInteractionEnds(reason: String) {
        self.deferredOpenAIWebRefreshPending = true
        self.menuLogger.debug(
            "OpenAI web refresh deferred until menu tracking ends",
            metadata: [
                "openMenus": "\(self.openMenus.count)",
                "reason": reason,
            ])
    }

    func applyDeferredMenuWorkAfterTrackingIfNeeded(reason: String) {
        guard self.openMenus.isEmpty else { return }
        self.schedulePersistentMenuPrewarm(reason: "\(reason)-close")
        self.scheduleDeferredRefreshAfterMenuTrackingIfNeeded(reason: reason)
    }

    private func scheduleDeferredRefreshAfterMenuTrackingIfNeeded(reason: String) {
        guard self.openMenus.isEmpty else { return }
        let shouldRefreshStore = self.deferredMenuOpenRefreshPending
        let shouldRefreshOpenAIWeb = self.deferredOpenAIWebRefreshPending
        guard shouldRefreshStore || shouldRefreshOpenAIWeb else { return }

        self.deferredMenuOpenRefreshPending = false
        self.deferredOpenAIWebRefreshPending = false
        self.deferredMenuRefreshTask?.cancel()
        self.deferredMenuRefreshTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard let self, !Task.isCancelled else { return }
            self.deferredMenuRefreshTask = nil
            guard self.openMenus.isEmpty else {
                if shouldRefreshStore {
                    self.deferredMenuOpenRefreshPending = true
                }
                if shouldRefreshOpenAIWeb {
                    self.deferredOpenAIWebRefreshPending = true
                }
                return
            }

            self.menuLogger.debug(
                "deferred menu work resumed after tracking",
                metadata: [
                    "openAIWeb": shouldRefreshOpenAIWeb ? "1" : "0",
                    "reason": reason,
                    "store": shouldRefreshStore ? "1" : "0",
                ])
            if shouldRefreshStore {
                self.refreshStore(
                    forceTokenUsage: false,
                    refreshOpenMenusWhenComplete: false,
                    interaction: .background,
                    allowOpenAIWebRefresh: false)
            }
            if shouldRefreshOpenAIWeb {
                self.store.requestOpenAIDashboardRefreshIfStale(reason: "after menu tracking: \(reason)")
            }
        }
    }

    func startResponsiveMenuSupportIfNeeded() {
        self.startMainRunLoopStallMonitorIfNeeded()
        self.schedulePersistentMenuPrewarm(reason: "startup")
    }

    private func startMainRunLoopStallMonitorIfNeeded() {
        guard !SettingsStore.isRunningTests else { return }
        guard self.mainRunLoopStallMonitor == nil else { return }

        let monitor = MainRunLoopStallMonitor(logger: self.menuLogger) { [weak self] in
            guard let self else { return [:] }
            var metadata: [String: String] = [
                "menuContentVersion": "\(self.menuContentVersion)",
                "openMenus": "\(self.openMenus.count)",
                "selectedProvider": self.selectedMenuProvider?.rawValue ?? "nil",
                "storeRefreshing": self.store.isRefreshing ? "1" : "0",
            ]
            if let provider = self.lastMenuProvider {
                metadata["lastMenuProvider"] = provider.rawValue
            }
            return metadata
        }
        self.mainRunLoopStallMonitor = monitor
        monitor.start()
    }

    func schedulePersistentMenuPrewarm(reason: String) {
        guard Self.menuRefreshEnabled else { return }
        guard !SettingsStore.isRunningTests else { return }
        guard self.openMenus.isEmpty else { return }

        self.persistentMenuPrewarmTask?.cancel()
        let delay: Duration = reason == "startup" ? .milliseconds(250) : .milliseconds(600)
        self.persistentMenuPrewarmTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled else { return }
            self.persistentMenuPrewarmTask = nil
            guard self.openMenus.isEmpty else { return }
            self.prewarmPersistentMenus(reason: reason)
        }
    }

    private func prewarmPersistentMenus(reason: String) {
        let startedAt = CACurrentMediaTime()
        let count = self.shouldMergeIcons
            ? self.prewarmMergedMenu()
            : self.prewarmSplitProviderMenus()
        let elapsed = CACurrentMediaTime() - startedAt
        guard count > 0 || elapsed >= 0.016 else { return }
        self.menuLogger.info(
            "persistent menus prewarmed",
            metadata: [
                "durationMs": String(format: "%.1f", elapsed * 1_000),
                "menus": "\(count)",
                "reason": reason,
            ])
    }

    private func prewarmMergedMenu() -> Int {
        let menu = self.mergedMenu ?? self.makeMenu()
        self.mergedMenu = menu
        if self.statusItem.menu !== menu {
            self.statusItem.menu = menu
        }
        return self.populateClosedMenuIfNeeded(menu, provider: self.resolvedMenuProvider()) ? 1 : 0
    }

    private func prewarmSplitProviderMenus() -> Int {
        var count = 0
        let fallback = self.fallbackProvider
        for provider in self.settings.orderedProviders() {
            if self.isEnabled(provider) {
                let menu = self.providerMenus[provider] ?? self.makeMenu(for: provider)
                self.providerMenus[provider] = menu
                let item = self.lazyStatusItem(for: provider)
                if item.menu !== menu {
                    item.menu = menu
                }
                count += self.populateClosedMenuIfNeeded(menu, provider: provider) ? 1 : 0
            } else if fallback == provider {
                let menu = self.fallbackMenu ?? self.makeMenu(for: nil)
                self.fallbackMenu = menu
                let item = self.lazyStatusItem(for: provider)
                if item.menu !== menu {
                    item.menu = menu
                }
                count += self.populateClosedMenuIfNeeded(menu, provider: nil) ? 1 : 0
            }
        }
        return count
    }

    private func populateClosedMenuIfNeeded(_ menu: NSMenu, provider: UsageProvider?) -> Bool {
        guard self.openMenus[ObjectIdentifier(menu)] == nil else { return false }
        guard self.menuNeedsRefresh(menu) else { return false }
        self.populateMenu(menu, provider: provider)
        self.markMenuFresh(menu)
        return true
    }

    private func closeHostedSubviewMenusForParentSwitch() {
        let hostedMenus = self.openMenus.values.filter { self.isHostedSubviewMenu($0) }
        for hostedMenu in hostedMenus {
            hostedMenu.cancelTrackingWithoutAnimation()
            self.forgetClosedMenu(hostedMenu)
        }
    }
}
