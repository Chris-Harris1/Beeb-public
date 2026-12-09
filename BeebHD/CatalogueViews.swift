// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI
import TVServices

private enum BeebTab: String, CaseIterable { case home = "Home", search = "Search", browse = "Browse", live = "Channels", uhd = "4K UHD", saved = "Saved", settings = "Settings"
    var icon: String {
        switch self {
        case .home: "house.fill"
        case .search: "magnifyingglass"
        case .browse: "square.grid.2x2"
        case .live: "dot.radiowaves.left.and.right"
        case .uhd: "4k.tv"
        case .saved: "bookmark"
        case .settings: "gearshape"
        }
    } }
struct HomeView: View {
    @StateObject private var catalogue = CatalogueStore()
    @StateObject private var index = CatalogueIndexStore()
    @StateObject private var library = Library()
    @StateObject private var history = WatchHistory()
    @AppStorage("homescreenLayout") private var homescreenLayout = "Modern"
    @AppStorage("modernNavigation") private var modernNavigation = "Sidebar"
    @AppStorage("display4KUHDCategory") private var display4KUHDCategory = true
    private var visibleTabs: [BeebTab] {
        BeebTab.allCases.filter { (display4KUHDCategory || $0 != .uhd) && (!ProfileStore.shared.kidsMode || [.home, .search, .live, .saved].contains($0)) }
    }
    private var modern: Bool { homescreenLayout == "Modern" }
    private var usesSidebar: Bool { modern && modernNavigation == "Sidebar" }
    @State private var tab = BeebTab.home
    @StateObject private var homeState = HomeState()
    @StateObject private var navigationMemory = NavigationFocusMemory()
    @State private var liveLaunch: LiveLaunch?
    @State private var shelfLink: TopShelfLinkRequest?
    @FocusState private var focusedTab: BeebTab?
    @FocusState private var menuIconFocused: Bool
    @FocusState private var profileItemFocused: Bool
    @State private var sidebarOpen = false
    @State private var iconFocusRequest = 0
    @ObservedObject private var profiles = ProfileStore.shared
    @State private var showProfilePicker = ProfileStore.shared.pickerRequired
    /// Settings › Remember place in each tab (A1), read once at launch. On: every visited tab keeps its own navigation
    /// stack alive behind the visible one (`keptTabsBody`). Off: the single shared stack in `body` rebuilds the tab on
    /// every switch, exactly as before.
    @State private var remembersTabs = UserDefaults.standard.bool(forKey: TabPlace.settingKey)
    /// Kept tabs only: tabs visited since launch (or since the last reset), the root views of each tab that are on
    /// screen (empty while a page is pushed over the root), each live header's height (hidden tabs keep a spacer of
    /// that height) and a request to focus the top bar after switching with it.
    @State private var keptTabs: [BeebTab] = []
    @State private var shownRoots: [BeebTab: Set<UUID>] = [:]
    @State private var headerHeights: [BeebTab: CGFloat] = [:]
    @State private var headerFocusRequest = 0
    @StateObject private var tabMemories = TabFocusMemories()
    /// The sidebar focus memory for what's on screen: one per tab when tabs are kept, else the shared one.
    private var activeMemory: NavigationFocusMemory { remembersTabs ? tabMemories.memory(for: tab) : navigationMemory }
    /// Kept tabs only: a page is pushed over this tab's root (and so over its header).
    private func pageOpen(_ value: BeebTab) -> Bool { shownRoots[value]?.isEmpty ?? false }
    /// Shared stack only: the root views on screen (empty while a page is pushed over the root), and a counter that
    /// rebuilds the stack (back to its root) when the sidebar opened from a page switches to another tab.
    @State private var sharedRoots: Set<UUID>?
    @State private var sharedStackReset = 0
    /// Shared stack only: a page is pushed over the root (and so over its header).
    private var sharedPageOpen: Bool { !remembersTabs && (sharedRoots?.isEmpty ?? false) }
    /// A page covers the header of the tab on screen, whichever way tabs are kept.
    private var pageOnScreen: Bool { remembersTabs ? pageOpen(tab) : sharedPageOpen }
    /// Last item in the top menu bar: the current person; opens the Who's watching picker.
    @ViewBuilder private var profileTab: some View {
        if profiles.profiles.count > 1 {
            Button { profiles.pickerRequired = false; showProfilePicker = true } label: {
                HStack(spacing: 8) { Image(systemName: "person.crop.circle.fill"); Text(profiles.currentProfile.name) }
            }.buttonStyle(ProfilePillStyle()).accessibilityLabel("Profile \(profiles.currentProfile.name). Select to switch profile.")
        }
    }
    @Environment(\.scenePhase) private var phase
    private var navigationButton: some View {
        Button {
            if sidebarOpen { closeSidebar() } else { openSidebar() }
        } label: {
            HStack(spacing: 14) {
                Image("BeebMark").resizable().scaledToFit().frame(width: 48, height: 48)
                    .shadow(color: .pink.opacity(menuIconFocused ? 0.85 : 0), radius: 20)
                    .shadow(color: .pink.opacity(menuIconFocused ? 0.45 : 0), radius: 8)
                Text("Beeb").font(.system(size: 36, weight: .bold)).foregroundStyle(.white)
            }.padding(.vertical, 16)
                .scaleEffect(menuIconFocused ? 1.035 : 1)

        }.buttonStyle(BeebTabStyle()).focused($menuIconFocused).focusEffectDisabled()
            .accessibilityLabel("Navigation").accessibilityValue(sidebarOpen ? "Expanded" : "Collapsed")
    }
    private var sidebarHeader: some View {
        HStack {
            if sidebarOpen || tab == .home {
                navigationButton.onMoveCommand { direction in
                    if sidebarOpen {
                        if direction == .down { focusedTab = tab }
                        if direction == .right { closeSidebar() }
                    } else if direction == .down || direction == .right {
                        homeState.heroFocusRequest += 1
                    }
                }
            } else { navigationButton }
            Spacer(minLength: 0)
        }.padding(.horizontal, 64).padding(.top, 48).padding(.bottom, 16)
    }
    private var headerBar: some View {
        Group {
            if usesSidebar { sidebarHeader }
            else { horizontalHeader.focusSection().defaultFocus($focusedTab, tab) }
        }
    }
    private var navigationIcon: some View {
        headerBar.onChange(of: profiles.current) { _, _ in if !visibleTabs.contains(tab) { tab = .home } }
        .onChange(of: profiles.kidsMode) { _, _ in if !visibleTabs.contains(tab) { tab = .home } }
        .fullScreenCover(isPresented: $showProfilePicker) {
            WhoIsWatchingView(required: profiles.pickerRequired, dismiss: { showProfilePicker = false }) { id in
                profiles.select(id)
                profiles.pickerRequired = false
                showProfilePicker = false
            }
        }
    }
    private var horizontalHeader: some View {
        HStack(spacing: modern ? 32 : 30) {
            HStack(spacing: 12) {
                Image("BeebMark").resizable().scaledToFit().frame(width: modern ? 48 : 64, height: modern ? 48 : 64)
                if modern { Text("Beeb").font(.system(size: 34, weight: .bold)) }
            }.accessibilityElement(children: .combine).accessibilityLabel("Beeb")
            if modern { Spacer(minLength: 12) }
            HStack(spacing: modern ? 4 : 14) {
                ForEach(visibleTabs, id: \.self) { value in
                    Button { tab = value; if remembersTabs { headerFocusRequest += 1 } } label: {
                        HStack(spacing: 8) {
                            if modern { Image(systemName: value.icon) }
                            Text(value.rawValue)
                        }.font(modern ? .system(size: 22, weight: .semibold) : .headline)
                            .padding(.horizontal, modern ? 20 : 24).padding(.vertical, 16)
                            .foregroundStyle(modern && focusedTab == value ? Color.black : .white.opacity(focusedTab == value || tab == value ? 1 : 0.7))
                            .background {
                                if modern {
                                    Capsule().fill(focusedTab == value ? Color.white : tab == value ? .white.opacity(0.13) : .clear)
                                        .shadow(color: .pink.opacity(focusedTab == value ? 0.55 : 0), radius: 20)
                                } else {
                                    RoundedRectangle(cornerRadius: 12).fill(.white.opacity(focusedTab == value ? 0.2 : tab == value ? 0.12 : 0))
                                }
                            }
                    }.buttonStyle(BeebTabStyle()).focused($focusedTab, equals: value).focusEffectDisabled()
                        .accessibilityAddTraits(tab == value ? .isSelected : [])
                        .accessibilityIdentifier("BeebTopbar" + value.rawValue)
                }
                profileTab
            }.padding(modern ? 8 : 0)
                .background {
                    if modern { Capsule().fill(.ultraThinMaterial).overlay { Capsule().strokeBorder(.white.opacity(0.18), lineWidth: 1) }.shadow(color: .black.opacity(0.3), radius: 20, y: 8) }
                }
            Spacer(minLength: 0)
        }.padding(.horizontal, 64).padding(.top, modern ? (tab == .home ? 64 : 24) : 18).padding(.bottom, 18)
    }
    private func menuItem(_ value: BeebTab) -> some View {
        BeebTabButton(tab: value, selected: tab, focus: $focusedTab) {
            let changed = tab != value
            // Shared stack: leaving a page for another tab starts that tab at its root, as switching tabs always has.
            if changed && sharedPageOpen { navigationMemory.forget(); sharedStackReset += 1 }
            tab = value
            closeSidebar(restore: !changed)
        }.onMoveCommand { direction in
            let values = visibleTabs
            let position = values.firstIndex(of: value) ?? 0
            switch direction {
            case .up:
                if position == 0 {
                    // A page open in this tab covers its header, so there's no Beeb button to move up to.
                    if !pageOnScreen { focusedTab = nil; menuIconFocused = true }
                }
                else { focusedTab = values[position - 1] }
            case .down:
                if position == values.count - 1 && showsSidebarProfileItem { focusedTab = nil; profileItemFocused = true }
                else { focusedTab = values[min(values.count - 1, position + 1)] }
            case .right: closeSidebar()
            default: break
            }
        }
    }
    private var sidebar: some View {
        GeometryReader { geometry in
            VStack(spacing: 12) {
                ForEach(visibleTabs.filter { $0 != .settings }, id: \.self) { menuItem($0) }
                Spacer(minLength: 24)
                // A plain 1-pt rule: it spans the panel's content width, so it keeps the same 18-pt inset as the rows on both sides.
                Rectangle().fill(.white.opacity(0.12)).frame(height: 1)
                if visibleTabs.contains(.settings) { menuItem(.settings) }
                else if showsSidebarProfileItem { sidebarProfileItem }
            }.padding(18).frame(width: 296, height: max(600, geometry.size.height - 196))
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 28))
                .overlay { RoundedRectangle(cornerRadius: 28).strokeBorder(.white.opacity(0.18), lineWidth: 1) }
                .shadow(color: .black.opacity(0.35), radius: 20, y: 8)
                .padding(.leading, 48).padding(.top, 148)
                .onAppear { focusedTab = tab }
                .onExitCommand { closeSidebar() }
        }.ignoresSafeArea()
    }
    /// Kids profiles hide Settings, which is where the sidebar layout switches profile, so offer the
    /// Who's watching picker in its place (the top menu bar has its own profile pill).
    private var showsSidebarProfileItem: Bool { !visibleTabs.contains(.settings) && profiles.profiles.count > 1 }
    private var sidebarProfileItem: some View {
        Button {
            closeSidebar()
            profiles.pickerRequired = false
            showProfilePicker = true
        } label: {
            // Same fixed-width icon slot as the tab rows (BeebTabButton), so the name lines up with their labels.
            HStack(spacing: 14) {
                Image(systemName: "person.crop.circle.fill").frame(width: 46, alignment: .center).accessibilityHidden(true)
                Text(profiles.currentProfile.name)
            }.font(.system(size: 25, weight: .semibold))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 20).frame(height: 68)
                .foregroundStyle(profileItemFocused ? Color.black : .white.opacity(0.75))
                .background(profileItemFocused ? Color.white : .clear, in: RoundedRectangle(cornerRadius: 18))
                .shadow(color: .pink.opacity(profileItemFocused ? 0.55 : 0), radius: 16)
        }.buttonStyle(BeebTabStyle()).focused($profileItemFocused).focusEffectDisabled()
            .accessibilityLabel("Profile \(profiles.currentProfile.name). Select to switch profile.")
            .onMoveCommand { direction in
                switch direction {
                case .up: profileItemFocused = false; focusedTab = visibleTabs.last
                case .right: closeSidebar()
                default: break
                }
            }
    }
    private func focusNavigation() {
        // Cancel a pending Down-to-hero request before moving focus back to the menu.
        homeState.heroFocusRequest = 0
        // Kept tabs: only scroll Home to the top when Home is the tab on screen.
        if !remembersTabs || tab == .home { homeState.scrollTopRequest += 1 }
        if usesSidebar { menuIconFocused = true } else { focusedTab = tab }
    }
    private func openSidebar() {
        guard usesSidebar, !sidebarOpen else { return }
        homeState.heroFocusRequest = 0
        iconFocusRequest = 0
        activeMemory.capture()
        withAnimation(.easeOut(duration: 0.2)) { sidebarOpen = true }
    }
    private func closeSidebar(restore: Bool = true) {
        guard sidebarOpen else { return }
        focusedTab = nil
        menuIconFocused = false
        profileItemFocused = false
        withAnimation(.easeOut(duration: 0.2), completionCriteria: .removed) {
            sidebarOpen = false
        } completion: {
            guard !sidebarOpen else { return }
            if remembersTabs { settleKeptTabFocus(sameTab: restore); return }
            if restore, navigationMemory.restore() { return }
            navigationMemory.discard()
            // On a page the root (hero, Beeb button) is covered: tvOS picks the page's default focus.
            if sharedPageOpen { return }
            if tab == .home { homeState.heroFocusRequest += 1 }
            else { iconFocusRequest += 1 }
        }
    }
    // MARK: Settings › Remember place in each tab on (A1)
    //
    // Every visited tab (except Settings) stays alive in its own NavigationStack, stacked in a ZStack. Only the selected
    // one is shown; the others are invisible, disabled, out of hit testing and accessibility, so the focus engine can't
    // reach them, and their header is a plain spacer (the live header, with its focus bindings, exists only once).
    // The sidebar is drawn above all the stacks, so Left at the left edge of a pushed page opens it as well.
    private var keptTabsBody: some View {
        ZStack {
            Color.beebBackground.ignoresSafeArea()
            ForEach(visibleTabs.filter { $0 == tab || ($0 != .settings && keptTabs.contains($0)) }, id: \.self) { value in
                keptTab(value)
            }
        }.background {
            // Outside every tab's stack, so pushed pages count too; Up to the top bar only when the root is on screen.
            NavigationEdgeObserver(enabled: !sidebarOpen && focusedTab == nil && !menuIconFocused,
                                   onLeft: usesSidebar ? openSidebar : nil,
                                   onUp: modern && !usesSidebar && !pageOpen(tab) ? focusNavigation : nil)
        }.overlay(alignment: .topLeading) {
            if usesSidebar && sidebarOpen { sidebar.transition(.move(edge: .leading).combined(with: .opacity)) }
        }
        // These hang off the header in the shared stack; here there is one header per tab, so they live once, up here.
        .onChange(of: profiles.current) { _, _ in
            if !visibleTabs.contains(tab) { tab = .home }
            dropHiddenKeptTabs()
        }
        .onChange(of: profiles.kidsMode) { _, _ in
            if !visibleTabs.contains(tab) { tab = .home }
            dropHiddenKeptTabs()
        }
        .fullScreenCover(isPresented: $showProfilePicker) {
            WhoIsWatchingView(required: profiles.pickerRequired, dismiss: { showProfilePicker = false }) { id in
                profiles.select(id)
                profiles.pickerRequired = false
                showProfilePicker = false
            }
        }
        .onAppear { keep(tab) }
        .onChange(of: tab) { old, new in keep(old); keep(new) }
        .onChange(of: homescreenLayout) { _, _ in dropHiddenKeptTabs() }
        .onChange(of: modernNavigation) { _, _ in dropHiddenKeptTabs() }
        .onChange(of: display4KUHDCategory) { _, _ in dropHiddenKeptTabs() }
        .task(id: headerFocusRequest) {
            // The top bar belongs to each tab, so switching with it replaces the focused button: focus the new one.
            guard headerFocusRequest > 0 else { return }
            do { try await Task.sleep(nanoseconds: 100_000_000) } catch { return }
            if !sidebarOpen && !pageOpen(tab) { focusedTab = tab }
        }
        .id("\(liveLaunch?.id.uuidString ?? "")-\(shelfLink?.id.uuidString ?? "")").environmentObject(history).tint(.pink)
    }
    private func keep(_ value: BeebTab) {
        if value != .settings && !keptTabs.contains(value) { keptTabs.append(value) }
    }
    /// After a profile, layout or 4K setting change, start the hidden tabs afresh (the visible one stays as it is).
    private func dropHiddenKeptTabs() {
        keptTabs = [tab]
        tabMemories.reset(keeping: tab)
    }
    private func keptTab(_ value: BeebTab) -> some View {
        let active = value == tab
        return NavigationStack {
            ZStack {
                Color.beebBackground.ignoresSafeArea()
                keptTabRoot(value)
            }
            .environment(\.beebFocusMemory, tabMemories.memory(for: value))
            .environment(\.beebOpenSidebar, usesSidebar ? openSidebar : nil)
            .environment(\.beebFocusNavigation, modern && !usesSidebar ? focusNavigation : nil)
            // Back on a tab's root goes Home, as in the shared stack (a closure or nil, so the tab keeps its identity).
            .onExitCommand(perform: active && value != .home ? { returnHome() } : nil)
            .modifier(RootVisibility { id, shown in rootVisibility(value, id: id, shown: shown) })
        }
        .environment(\.beebTabActive, active)
        // While the sidebar is open over a pushed page, the page is disabled like the root content is.
        .disabled(!active || (sidebarOpen && pageOpen(value)))
        .opacity(active ? 1 : 0)
        .allowsHitTesting(active)
        .accessibilityHidden(!active)
        .zIndex(active ? 1 : 0)
    }
    @ViewBuilder private func keptTabRoot(_ value: BeebTab) -> some View {
        if value == .home && modern && !profiles.kidsMode {
            DiscoveryHome(catalogue: catalogue, index: index, library: library, state: homeState,
                          header: keptHeader(value), menuOpen: sidebarOpen && value == tab,
                          focusHeader: focusNavigation)
        } else {
            VStack(spacing: 0) {
                keptHeader(value)
                keptTabContent(value).disabled(sidebarOpen)
            }
        }
    }
    /// The same views as the shared stack's switch.
    @ViewBuilder private func keptTabContent(_ value: BeebTab) -> some View {
        switch value {
        case .home:
            if profiles.kidsMode { KidsHomeView(catalogue: catalogue, library: library) }
            else { ClassicDiscoveryHome(catalogue: catalogue, index: index, library: library, state: homeState) }
        case .uhd: UHDCategoryView(index: index, catalogue: catalogue, library: library)
        case .browse: BrowseView(catalogue: catalogue, library: library, index: index)
        case .search: CatalogueSearchView(index: index, catalogue: catalogue, library: library)
        case .live: LiveView(launch: liveLaunch, library: library)
        case .saved: SavedProgrammes(catalogue: catalogue, library: library)
        case .settings: SettingsView(catalogue: catalogue)
        }
    }
    /// The live header (Beeb button or top bar) on the visible tab; a spacer of the same height on hidden ones, so no
    /// second copy of the header's focus bindings exists and nothing moves when the tab is shown again.
    @ViewBuilder private func keptHeader(_ value: BeebTab) -> some View {
        if value == tab {
            headerBar.background {
                GeometryReader { proxy in
                    Color.clear
                        .onAppear { headerHeights[value] = proxy.size.height }
                        .onChange(of: proxy.size.height) { _, height in headerHeights[value] = height }
                }
            }
        } else {
            Color.clear.frame(height: headerHeights[value] ?? 0).accessibilityHidden(true)
        }
    }
    private func rootVisibility(_ value: BeebTab, id: UUID, shown: Bool) {
        var roots = shownRoots[value] ?? []
        if shown { roots.insert(id) } else {
            roots.remove(id)
            // What the tab remembered is under the pushed page now; it remembers again once its root is back.
            tabMemories.memory(for: value).forget()
        }
        // A tab that is no longer kept (dropped, or Settings left) has no page open: it starts afresh next time.
        shownRoots[value] = roots.isEmpty && value != tab && !keptTabs.contains(value) ? nil : roots
    }
    private func returnHome() {
        sidebarOpen = false; tab = .home
        if !pageOpen(.home) { homeState.heroFocusRequest += 1 }
    }
    /// After the sidebar closes: back to where you were in this tab (or, after a switch, where you last were in the new
    /// tab), else the hero (Home) or the Beeb button. With a page open in the tab, its root and header are covered, so
    /// focus is left to tvOS, which picks the page's default (e.g. Play / Resume).
    private func settleKeptTabFocus(sameTab: Bool) {
        let memory = tabMemories.memory(for: tab)
        guard !pageOpen(tab) else { memory.discard(); return }
        if sameTab ? memory.restore() : memory.restoreLatest() { return }
        memory.discard()
        if tab == .home { homeState.heroFocusRequest += 1 } else { iconFocusRequest += 1 }
    }
    /// Settings › Remember place in each tab off (the default): one NavigationStack shared by every tab; `.id(tab)`
    /// rebuilds the tab's content on each switch. On the root, the edge observer and sidebar live inside the stack, as
    /// they always have. A pushed page covers both, so while one is open a second observer and the sidebar sit above
    /// the stack: Left at a page's left edge opens the sidebar over the page.
    private var sharedStackBody: some View {
        NavigationStack {
            ZStack {
                Color.beebBackground.ignoresSafeArea()
                if tab == .home && modern && !profiles.kidsMode {
                    DiscoveryHome(catalogue: catalogue, index: index, library: library, state: homeState,
                                  header: navigationIcon, menuOpen: sidebarOpen,
                                  focusHeader: focusNavigation)
                } else {
                    VStack(spacing: 0) {
                        navigationIcon
                        Group {
                            switch tab {
                            case .home:
                                if profiles.kidsMode { KidsHomeView(catalogue: catalogue, library: library) }
                                else { ClassicDiscoveryHome(catalogue: catalogue, index: index, library: library, state: homeState) }
                            case .uhd: UHDCategoryView(index: index, catalogue: catalogue, library: library)
                            case .browse: BrowseView(catalogue: catalogue, library: library, index: index)
                            case .search: CatalogueSearchView(index: index, catalogue: catalogue, library: library)
                            case .live: LiveView(launch: liveLaunch, library: library)
                            case .saved: SavedProgrammes(catalogue: catalogue, library: library)
                            case .settings: SettingsView(catalogue: catalogue)
                            }
                        }.id(tab).disabled(sidebarOpen)
                    }
                }
            }.background {
                NavigationEdgeObserver(enabled: !sidebarOpen && focusedTab == nil && !menuIconFocused,
                                       onLeft: usesSidebar ? openSidebar : nil,
                                       onUp: modern && !usesSidebar ? focusNavigation : nil)
            }.environment(\.beebFocusMemory, navigationMemory)
            .environment(\.beebOpenSidebar, usesSidebar ? openSidebar : nil)
            .environment(\.beebFocusNavigation, modern && !usesSidebar ? focusNavigation : nil)
            .modifier(RootBackAction(active: tab != .home) {
                sidebarOpen = false; tab = .home; homeState.heroFocusRequest += 1
            }).overlay(alignment: .topLeading) {
                if usesSidebar && sidebarOpen && !sharedPageOpen { sidebar.transition(.move(edge: .leading).combined(with: .opacity)) }
            }.modifier(RootVisibility { id, shown in sharedRootVisibility(id: id, shown: shown) })
        }
        .id(sharedStackReset)
        // While the sidebar is open over a pushed page, the page is disabled like the root content is.
        .disabled(sidebarOpen && sharedPageOpen)
        .background {
            // Outside the stack, so it sees the pushed page; the root keeps its own observer (Up to the top bar).
            NavigationEdgeObserver(enabled: usesSidebar && sharedPageOpen && !sidebarOpen && focusedTab == nil && !menuIconFocused,
                                   onLeft: openSidebar)
        }.overlay(alignment: .topLeading) {
            if usesSidebar && sidebarOpen && sharedPageOpen { sidebar.transition(.move(edge: .leading).combined(with: .opacity)) }
        }
        .id("\(liveLaunch?.id.uuidString ?? "")-\(shelfLink?.id.uuidString ?? "")").environmentObject(history).tint(.pink)
    }
    private func sharedRootVisibility(id: UUID, shown: Bool) {
        var roots = sharedRoots ?? []
        if shown { roots.insert(id) } else { roots.remove(id) }
        let wasOpen = sharedRoots.map { $0.isEmpty } ?? false
        sharedRoots = roots
        // The root's remembered place is covered by a page; it's used again once the root is back.
        if roots.isEmpty && !wasOpen { navigationMemory.pause() }
        if !roots.isEmpty && wasOpen { navigationMemory.resume() }
    }
    var body: some View {
        Group {
            if remembersTabs { keptTabsBody } else { sharedStackBody }
        }
        .overlay { TopShelfLinkHost(request: shelfLink, catalogue: catalogue, library: library).environmentObject(history).tint(.pink) }
        .onReceive(library.$saved) { TopShelfPublisher.publish(saved: $0, records: history.records) }
        .onReceive(history.$records) { TopShelfPublisher.publish(saved: library.saved, records: $0) }
        .task(id: iconFocusRequest) {
            guard iconFocusRequest > 0 else { return }
            do { try await Task.sleep(nanoseconds: 150_000_000) } catch { return }
            if !sidebarOpen && tab != .home && !pageOnScreen { menuIconFocused = true }
        }
        .onChange(of: menuIconFocused) { _, focused in
            if focused && !sidebarOpen {
                let target = $menuIconFocused
                activeMemory.remember { target.wrappedValue = true }
            }
        }
        .onChange(of: focusedTab) { _, focused in
            if focused != nil { homeState.heroFocusRequest = 0 }
        }
        .onChange(of: homescreenLayout) { _, _ in sidebarOpen = false; focusedTab = nil; menuIconFocused = false }
        .onChange(of: display4KUHDCategory) { _, visible in
            guard !visible else { return }
            if tab == .uhd { tab = .home; homeState.heroFocusRequest += 1 }
            if focusedTab == .uhd { focusedTab = .home }
        }
        .onChange(of: modernNavigation) { _, _ in sidebarOpen = false; focusedTab = nil; menuIconFocused = false }
        .onOpenURL { url in
            sidebarOpen = false
            if remembersTabs { keptTabs = []; tabMemories.reset(keeping: nil) }   // every tab is rebuilt (see .id)
            if let link = BeebLink.parse(url) {
                NotificationCenter.default.post(name: .beebLaunchLive, object: nil)
                shelfLink = TopShelfLinkRequest(link: link)
                return
            }
            guard let id = LiveChannelLink.channelID(from: url) else { return }
            if tab != .live { NotificationCenter.default.post(name: .beebLaunchLive, object: nil) }
            liveLaunch = LiveLaunch(channelID: id)
            tab = .live
        }
        .task {
            TVTopShelfContentProvider.topShelfContentDidChange()
            #if DEBUG
            if ProcessInfo.processInfo.environment["BEEB_LIVE_ROUTE_VALIDATE"] == "1" { return }
            #endif
            catalogue.programmeOpened = { show, sourceID in Task { await index.record(show, replacingID: sourceID) } }
            await index.prepare(); await catalogue.boot()
        }
        .task(id: "\(phase)-\(index.refreshRevision)") {
            #if DEBUG
            if ProcessInfo.processInfo.environment["BEEB_LIVE_ROUTE_VALIDATE"] == "1" || ProcessInfo.processInfo.environment["BEEB_UI_PREVIEW"] == "review" { return }
            #endif
            if phase == .active { await index.maintain() }
        }
        #if DEBUG
        .onAppear { if let value = ProcessInfo.processInfo.environment["BEEB_UI_TAB"], let selected = visibleTabs.first(where: { $0.rawValue.lowercased() == value }) { tab = selected } }
        #endif
        .onChange(of: phase) { _, value in if value == .active { Task { await catalogue.refreshHome() } } }
    }
}
private struct BeebTabButton: View {
    let tab: BeebTab
    let selected: BeebTab
    let focus: FocusState<BeebTab?>.Binding
    let action: () -> Void
    private var focused: Bool { focus.wrappedValue == tab }
    var body: some View {
        Button(action: action) {
            // Every icon gets the same fixed-width slot (centred), so all labels start at the same x.
            HStack(spacing: 14) {
                Image(systemName: tab.icon).frame(width: 46, alignment: .center).accessibilityHidden(true)
                Text(tab.rawValue)
            }.font(.system(size: 25, weight: .semibold))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 20).frame(height: 68)
                .foregroundStyle(focused ? Color.black : .white.opacity(selected == tab ? 1 : 0.75))
                .background(focused ? Color.white : selected == tab ? .white.opacity(0.1) : .clear, in: RoundedRectangle(cornerRadius: 18))
                .shadow(color: .pink.opacity(focused ? 0.55 : 0), radius: 16)
        }.buttonStyle(BeebTabStyle()).focused(focus, equals: tab).focusEffectDisabled()
            .accessibilityAddTraits(selected == tab ? .isSelected : [])
    }
}
private struct BeebTabStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { configuration.label.opacity(configuration.isPressed ? 0.7 : 1) }
}
private struct CinematicBackdrop: View {
    let url: URL?
    var body: some View {
        GeometryReader { geometry in
            ZStack {
                // Artwork on the page colour, masked so its left and bottom edges dissolve into it (no box edge),
                // then a scrim of the same colour (never black) so the text area stays near-solid over light artwork.
                Color.beebBackground
                if let url {
                    AsyncImage(url: url) { image in
                        image.resizable().scaledToFit()
                            .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .white, location: 0.4), .init(color: .white, location: 1)], startPoint: .leading, endPoint: .trailing))
                            .mask(LinearGradient(stops: [.init(color: .white, location: 0), .init(color: .white, location: 0.55), .init(color: .clear, location: 1)], startPoint: .top, endPoint: .bottom))
                    } placeholder: { Color.clear }
                        .frame(width: geometry.size.width, height: geometry.size.height, alignment: .trailing)
                    LinearGradient(stops: [.init(color: .beebBackground, location: 0), .init(color: .beebBackground.opacity(0.9), location: 0.4), .init(color: .beebBackground.opacity(0), location: 0.75)], startPoint: .leading, endPoint: .trailing)
                    LinearGradient(stops: [.init(color: .beebBackground.opacity(0), location: 0.45), .init(color: .beebBackground.opacity(0.9), location: 0.85), .init(color: .beebBackground, location: 1)], startPoint: .top, endPoint: .bottom)
                }
            }
        }.allowsHitTesting(false).accessibilityHidden(true)
    }
}
private struct CinematicActionStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        CinematicActionSurface(content: configuration.label, pressed: configuration.isPressed)
    }
}
private struct CinematicActionSurface<Content: View>: View {
    let content: Content
    let pressed: Bool
    @Environment(\.isFocused) private var focused
    var body: some View {
        content.font(.system(size: 26, weight: .semibold)).padding(.horizontal, 34).padding(.vertical, 22)
            .foregroundStyle(focused ? Color.black : Color.white)
            .background(focused ? Color.white : Color.white.opacity(0.12), in: Capsule())
            .overlay { Capsule().strokeBorder(.white.opacity(focused ? 0.9 : 0.22), lineWidth: 1) }
            .shadow(color: Color(red: 1, green: 0.04, blue: 0.43).opacity(focused ? 0.65 : 0), radius: 26, y: 4)
            .scaleEffect(pressed ? 0.98 : focused ? 1.035 : 1)
            .animation(.easeOut(duration: 0.18), value: focused).focusEffectDisabled()
    }
}
private struct BannerRotationKey: Hashable { let index: Int; let count: Int; let paused: Bool }
@MainActor final class HomeState: ObservableObject { @Published var banner = 0; @Published var heroFocusRequest = 0; @Published var scrollTopRequest = 0 }
struct DiscoveryHome<Header: View>: View {
    @ObservedObject var catalogue: CatalogueStore
    @ObservedObject var index: CatalogueIndexStore
    @ObservedObject var library: Library
    @ObservedObject var state: HomeState
    let header: Header
    let menuOpen: Bool
    let focusHeader: () -> Void
    @Environment(\.beebFocusMemory) private var focusMemory
    @Environment(\.scenePhase) private var phase
    @Environment(\.beebOpenSidebar) private var openSidebar
    @Environment(\.beebTabActive) private var tabActive
    @FocusState private var bannerFocused: Bool
    @FocusState private var heroSaveFocused: Bool
    @FocusState private var focusedCard: String?
    @EnvironmentObject private var history: WatchHistory
    @State private var visible = false
    private var rotationKey: BannerRotationKey {
        BannerRotationKey(index: state.banner, count: catalogue.home?.features.count ?? 0, paused: !visible || !tabActive || bannerFocused || heroSaveFocused || menuOpen || phase != .active)
    }
    /// "Resume" when an episode of the featured programme is part-watched, otherwise "Play".
    private func heroLabel(_ feature: HomeFeature) -> String {
        if let record = history.records.first(where: { $0.id == feature.show.id }), !record.completed { return "Resume" }
        return "Play"
    }
    private var feature: HomeFeature? {
        guard let features = catalogue.home?.features, !features.isEmpty else { return nil }
        return features[min(state.banner, features.count - 1)]
    }
    var body: some View {
        ScrollViewReader { scroll in
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                VStack(spacing: 0) {
                    header
                    if let feature {
                        VStack(alignment: .leading, spacing: 22) {
                            Spacer(minLength: 0)
                            Text("FEATURED").font(.system(size: 22, weight: .semibold)).tracking(5).foregroundStyle(.pink)
                            Text(feature.headline).font(.system(size: 64, weight: .bold)).lineLimit(2)
                                .frame(maxWidth: 1000, alignment: .leading)
                            Text(feature.synopsis).font(.system(size: 27)).lineLimit(2)
                                .foregroundStyle(.white.opacity(0.85)).frame(maxWidth: 950, alignment: .leading)
                            if feature.show.uhdListed == true { UHDListedBadge(hdr: false) }
                            HStack {
                                // Plays straight away: resumes a part-watched episode, else the next or first episode
                                // (or the programme itself when it is a single film/one-off).
                                NavigationLink {
                                    CatalogueShowView(show: feature.show, catalogue: catalogue, library: library, autoPlay: true)
                                } label: {
                                    Label(heroLabel(feature), systemImage: "play.fill")
                                }.buttonStyle(CinematicActionStyle()).focused($bannerFocused).disabled(menuOpen).padding(.top, 8)
                                    .onMoveCommand { direction in
                                        guard bannerFocused else { return }
                                        if direction == .left {
                                            if let openSidebar { openSidebar() } else { advanceBanner(by: -1) }
                                        }
                                        if direction == .right { heroSaveFocused = true }
                                        if direction == .up { bannerFocused = false; focusHeader() }
                                    }
                                    .accessibilityAdjustableAction { direction in
                                        switch direction {
                                        case .increment: advanceBanner(by: 1)
                                        case .decrement: advanceBanner(by: -1)
                                        @unknown default: break
                                        }
                                    }
                                // Save sits right of Play; Right again moves to the next featured programme.
                                ProgrammeBookmarkButton(show: feature.show, library: library)
                                    .focused($heroSaveFocused).disabled(menuOpen).padding(.top, 8).padding(.leading, 20)
                                    .onMoveCommand { direction in
                                        guard heroSaveFocused else { return }
                                        if direction == .right { advanceBanner(by: 1) }
                                        if direction == .left { bannerFocused = true }
                                        if direction == .up { heroSaveFocused = false; focusHeader() }
                                    }
                                let count = catalogue.home?.features.count ?? 0
                                if count > 1 {   // page dots
                                    let shown = min(state.banner, count - 1)
                                    HStack(spacing: 10) {
                                        ForEach(0..<count, id: \.self) { index in
                                            Capsule().fill(.white.opacity(index == shown ? 0.95 : 0.35))
                                                .frame(width: index == shown ? 28 : 10, height: 10)
                                        }
                                    }.padding(.top, 8).padding(.leading, 36).animation(.easeOut(duration: 0.2), value: shown)
                                }
                                Spacer(minLength: 0)
                            }.frame(maxWidth: .infinity, alignment: .leading).focusSection()
                            Spacer(minLength: 0)
                        }.frame(maxWidth: .infinity, minHeight: 440, maxHeight: 440, alignment: .leading)
                             .padding(.leading, menuOpen ? 368 : 64).padding(.trailing, 64).padding(.top, 26).padding(.bottom, 50)
                            .animation(.easeOut(duration: 0.2), value: menuOpen)
                    }
                }.background { CinematicBackdrop(url: feature?.image) }.clipped().id("home-header")
                VStack(alignment: .leading, spacing: 34) {
                    if let error = catalogue.error { Text(error).foregroundStyle(.orange).font(.callout) }
                    if let feed = catalogue.home {
                    ContinueWatchingRow(catalogue: catalogue, library: library)
                    // "Because you watched …" rows go after BBC's first two rows.
                    ForEach(feed.rows.prefix(2)) { row in HomeShowRow(row: row, catalogue: catalogue, library: library, focusedCard: $focusedCard) }
                    BecauseYouWatchedRows(index: index, catalogue: catalogue, library: library, focusedCard: $focusedCard)
                    ForEach(feed.rows.dropFirst(2)) { row in HomeShowRow(row: row, catalogue: catalogue, library: library, focusedCard: $focusedCard) }
                } else if catalogue.loading { ProgressView("Getting the latest programmes…") }
                else { Button("Retry homepage") { Task { await catalogue.refreshHome(force: true) } } }
                }.disabled(menuOpen).padding(.leading, menuOpen ? 368 : 64).padding(.trailing, 64)
                    .padding(.top, 34).padding(.bottom, 60)
                    .animation(.easeOut(duration: 0.2), value: menuOpen)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.beebBackground)
            }
        }.ignoresSafeArea().scrollClipDisabled()
        .task(id: state.scrollTopRequest) {
            guard state.scrollTopRequest > 0 else { return }
            scroll.scrollTo("home-header", anchor: .top)
        }
        .onChange(of: bannerFocused) { _, focused in
            if focused {
                let target = $bannerFocused
                focusMemory?.remember { target.wrappedValue = true }
                scroll.scrollTo("home-header", anchor: .top)
            }
        }
        .onChange(of: focusedCard) { _, card in
            if let card {
                let target = $focusedCard
                focusMemory?.remember { target.wrappedValue = card }
            }
        }
        .task(id: state.heroFocusRequest) {
            guard state.heroFocusRequest > 0, feature != nil, !menuOpen else { return }
            scroll.scrollTo("home-header", anchor: .top)
            let request = state.heroFocusRequest
            do { try await Task.sleep(nanoseconds: 150_000_000) } catch { return }
            guard state.heroFocusRequest == request, !menuOpen else { return }
            bannerFocused = true
            scroll.scrollTo("home-header", anchor: .top)
        }
        .onAppear { visible = true }
        .task(id: phase) {
            #if DEBUG
            guard phase == .active else { return }
            do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch { return }
            if ProcessInfo.processInfo.environment["BEEB_UI_PREVIEW"] == "cards" { focusedCard = "preview:preview-0" }
            if ProcessInfo.processInfo.environment["BEEB_UI_PREVIEW"] == "banner-focused" || ProcessInfo.processInfo.environment["BEEB_HOME_HERO_FOCUS"] == "1" { bannerFocused = true }
            #endif
        }
        .onDisappear { visible = false }
        .modifier(NewEpisodeChecks(catalogue: catalogue, library: library))
        .onChange(of: rotationKey) { _, _ in recordBannerValidation() }
        .task(id: rotationKey) {
            guard !rotationKey.paused, rotationKey.count > 1 else { return }
            do { try await Task.sleep(nanoseconds: 8_000_000_000) } catch { return }
            guard !Task.isCancelled, visible, tabActive, !bannerFocused, !heroSaveFocused, !menuOpen, phase == .active else { return }
            withAnimation(.easeInOut(duration: 0.4)) { state.banner = (state.banner + 1) % rotationKey.count }
        }
    }
    }
    private func advanceBanner(by offset: Int) {
        let count = catalogue.home?.features.count ?? 0
        guard count > 1 else { return }
        withAnimation(.easeInOut(duration: 0.25)) {
            state.banner = (min(state.banner, count - 1) + offset + count) % count
        }
    }
    private func recordBannerValidation() {
        #if DEBUG
        guard ProcessInfo.processInfo.environment["BEEB_UI_PREVIEW"] != nil else { return }
        let values: [String: Any] = ["index": state.banner, "count": rotationKey.count, "focused": bannerFocused, "visible": visible, "active": phase == .active, "timestamp": Date().timeIntervalSince1970]
        let output = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("UI-validation.json")
        if let data = try? JSONSerialization.data(withJSONObject: values) { try? data.write(to: output, options: .atomic) }
        #endif
    }

}
/// One home row of programme cards (BBC's rows and the "Because you watched" rows).
private struct HomeShowRow: View {
    let row: HomeRow
    @ObservedObject var catalogue: CatalogueStore
    @ObservedObject var library: Library
    let focusedCard: FocusState<String?>.Binding
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(row.title).font(.title2).bold().lineLimit(1)
            ScrollView(.horizontal) {
                LazyHStack(spacing: 28) {
                    ForEach(row.shows) { show in
                        NavigationLink { CatalogueShowView(show: show, catalogue: catalogue, library: library) } label: { HomeProgrammeCard(show: show, poster: row.usesPosters).frame(width: row.usesPosters ? 260 : CardMetrics.row) }.buttonStyle(ProgrammeCardStyle()).accessibilityLabel(show.title).focused(focusedCard, equals: "\(row.id):\(show.id)").programmeMenu(show, library: library)
                    }
                }.padding(.vertical, 30).padding(.horizontal, 24)
            }.scrollClipDisabled().padding(.horizontal, -24)
        }
    }
}
/// Remembers the last "Because you watched" result, so it's worked out again only when the history order or the
/// catalogue index changes, not on every focus move.
@MainActor private final class BecauseYouWatchedMemo: ObservableObject {
    private var key = ""
    private var cached: [HomeRow] = []
    func rows(records: [WatchRecord], index: CatalogueIndexStore) -> [HomeRow] {
        let key = "\(index.searchRevision)|" + records.prefix(12).map(\.id).joined(separator: ",")
        if key != self.key {
            self.key = key
            cached = BecauseYouWatched.rows(records: records, catalogue: index.snapshot.catalogue)
        }
        return cached
    }
}
/// Up to two "Because you watched <Title>" rows (C4); nothing at all when there is no history or no match.
private struct BecauseYouWatchedRows: View {
    @ObservedObject var index: CatalogueIndexStore
    @ObservedObject var catalogue: CatalogueStore
    @ObservedObject var library: Library
    let focusedCard: FocusState<String?>.Binding
    @EnvironmentObject private var history: WatchHistory
    @StateObject private var memo = BecauseYouWatchedMemo()
    var body: some View {
        ForEach(memo.rows(records: history.records, index: index)) { row in
            HomeShowRow(row: row, catalogue: catalogue, library: library, focusedCard: focusedCard)
        }
    }
}
private struct ClassicDiscoveryHome: View {
    @ObservedObject var catalogue: CatalogueStore
    @ObservedObject var index: CatalogueIndexStore
    @ObservedObject var library: Library
    @ObservedObject var state: HomeState
    @Environment(\.scenePhase) private var phase
    @Environment(\.beebTabActive) private var tabActive
    @FocusState private var bannerFocused: Bool
    @FocusState private var focusedCard: String?
    @State private var visible = false
    private var rotationKey: BannerRotationKey {
        BannerRotationKey(index: state.banner, count: catalogue.home?.features.count ?? 0, paused: !visible || !tabActive || bannerFocused || phase != .active)
    }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 34) {
                if let error = catalogue.error { Text(error).foregroundStyle(.orange).font(.callout) }
                if catalogue.home == nil { ContinueWatchingRow(catalogue: catalogue, library: library) }
                if let feed = catalogue.home {
                    if !feed.features.isEmpty {
                        let index = min(state.banner, feed.features.count - 1)
                        let feature = feed.features[index]
                        NavigationLink { CatalogueShowView(show: feature.show, catalogue: catalogue, library: library, autoPlay: true) } label: {
                            ZStack(alignment: .bottomLeading) {
                                Color.clear.overlay {
                                    GeometryReader { geometry in
                                        AsyncImage(url: feature.image) { $0.resizable().scaledToFill() } placeholder: { Rectangle().fill(.gray.opacity(0.15)) }
                                            .frame(width: geometry.size.width, height: geometry.size.height).clipped()
                                    }
                                }
                                LinearGradient(colors: [.clear, .black.opacity(0.95)], startPoint: .top, endPoint: .bottom)
                                VStack(alignment: .leading, spacing: 14) {
                                    Text("NEW & TRENDING").font(.caption).tracking(4).foregroundStyle(.pink)
                                    Text(feature.headline).font(.system(size: 48, weight: .bold)).lineLimit(2)
                                    Text(feature.synopsis).font(.title3).lineLimit(2).frame(maxWidth: 1000, alignment: .leading)
                                }.padding(38)
                            }.aspectRatio(2.35, contentMode: .fit).cornerRadius(18)
                        }.buttonStyle(ProgrammeCardStyle()).focused($bannerFocused)
                        .onMoveCommand { direction in
                            guard bannerFocused else { return }
                            switch direction {
                            case .left: advanceBanner(by: -1)
                            case .right: advanceBanner(by: 1)
                            default: break
                            }
                        }
                        .accessibilityAdjustableAction { direction in
                            switch direction {
                            case .increment: advanceBanner(by: 1)
                            case .decrement: advanceBanner(by: -1)
                            @unknown default: break
                            }
                        }
                        // Match the 30-point bottom focus space beneath programme rows.
                        .padding(.bottom, 30)
                    }
                    ContinueWatchingRow(catalogue: catalogue, library: library)
                    // "Because you watched …" rows go after BBC's first two rows.
                    ForEach(feed.rows.prefix(2)) { row in HomeShowRow(row: row, catalogue: catalogue, library: library, focusedCard: $focusedCard) }
                    BecauseYouWatchedRows(index: index, catalogue: catalogue, library: library, focusedCard: $focusedCard)
                    ForEach(feed.rows.dropFirst(2)) { row in HomeShowRow(row: row, catalogue: catalogue, library: library, focusedCard: $focusedCard) }
                } else if catalogue.loading { ProgressView("Getting the latest programmes…") }
                else { Button("Retry homepage") { Task { await catalogue.refreshHome(force: true) } } }
            }.padding(.horizontal, 64).padding(.vertical, 26)
        }.scrollClipDisabled()
        .onAppear { visible = true }
        .task(id: phase) {
            #if DEBUG
            guard phase == .active else { return }
            do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch { return }
            if ProcessInfo.processInfo.environment["BEEB_UI_PREVIEW"] == "cards" { focusedCard = "preview:preview-0" }
            if ProcessInfo.processInfo.environment["BEEB_UI_PREVIEW"] == "banner-focused" || ProcessInfo.processInfo.environment["BEEB_HOME_HERO_FOCUS"] == "1" { bannerFocused = true }
            #endif
        }
        .task(id: state.heroFocusRequest) {
            guard state.heroFocusRequest > 0 else { return }; bannerFocused = true
        }
        .onDisappear { visible = false }
        .modifier(NewEpisodeChecks(catalogue: catalogue, library: library))
        .onChange(of: rotationKey) { _, _ in recordBannerValidation() }
        .task(id: rotationKey) {
            guard !rotationKey.paused, rotationKey.count > 1 else { return }
            do { try await Task.sleep(nanoseconds: 8_000_000_000) } catch { return }
            guard !Task.isCancelled, visible, tabActive, !bannerFocused, phase == .active else { return }
            withAnimation(.easeInOut(duration: 0.4)) { state.banner = (state.banner + 1) % rotationKey.count }
        }
    }
    private func advanceBanner(by offset: Int) {
        let count = catalogue.home?.features.count ?? 0
        guard count > 1 else { return }
        withAnimation(.easeInOut(duration: 0.25)) {
            state.banner = (min(state.banner, count - 1) + offset + count) % count
        }
    }
    private func recordBannerValidation() {
        #if DEBUG
        guard ProcessInfo.processInfo.environment["BEEB_UI_PREVIEW"] != nil else { return }
        let values: [String: Any] = ["index": state.banner, "count": rotationKey.count, "focused": bannerFocused, "visible": visible, "active": phase == .active, "timestamp": Date().timeIntervalSince1970]
        let output = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("UI-validation.json")
        if let data = try? JSONSerialization.data(withJSONObject: values) { try? data.write(to: output, options: .atomic) }
        #endif
    }

}
@MainActor final class BrowseState: ObservableObject {
    /// Kept for the app's lifetime so Browse reopens on the mode you left it in.
    static let shared = BrowseState()
    @Published var mode = "Categories"
}
struct BrowseView: View {
    @Environment(\.beebFocusMemory) private var focusMemory
    @Environment(\.beebOpenSidebar) private var openSidebar
    @Environment(\.beebFocusNavigation) private var focusNavigation
    @ObservedObject var catalogue: CatalogueStore
    @ObservedObject var library: Library
    @ObservedObject var index: CatalogueIndexStore
    @AppStorage("display4KUHDCategory") private var display4KUHDCategory = true
    @StateObject private var state = BrowseState.shared
    @FocusState private var categoryFocus: String?
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 30) {
                Text("Browse").font(.system(size: 48, weight: .bold))
                BeebNavigationSegments(title: "Browse by", options: ["Categories", "A–Z"], selection: $state.mode)
                    .frame(width: 520)
                if state.mode == "Categories" {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 24), count: 3), spacing: 24) {
                        if display4KUHDCategory {
                            NavigationLink { UHDCategoryView(index: index, catalogue: catalogue, library: library) } label: {
                                CategoryTile(title: "4K UHD", icon: "4k.tv")
                            }.buttonStyle(ProgrammeCardStyle()).rememberSidebarFocus()
                        }
                        ForEach(catalogue.genres) { genre in
                            NavigationLink { ProgrammePage(title: genre.title, category: genre.id, letter: nil, catalogue: catalogue, library: library) } label: {
                                CategoryTile(title: genre.title, icon: CategoryTile.icon(genre.id))
                            }.buttonStyle(ProgrammeCardStyle()).focused($categoryFocus, equals: genre.id)
                        }
                    }
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 150))], spacing: 24) {
                        ForEach(CatalogueAPI.letters, id: \.self) { letter in
                            NavigationLink { ProgrammePage(title: letter.uppercased(), category: nil, letter: letter, catalogue: catalogue, library: library) } label: {
                                Text(letter.uppercased()).font(.title2).frame(maxWidth: .infinity, minHeight: 75)
                            }.rememberSidebarFocus()
                        }
                    }
                }
            }.padding(.horizontal, 60).padding(.top, 24).padding(.bottom, 60)
        }.onChange(of: categoryFocus) { _, category in
            if let category {
                let target = $categoryFocus
                focusMemory?.remember { target.wrappedValue = category }
            }
        }
    }
}
private struct CategoryTile: View {
    let title: String
    let icon: String
    var body: some View {
        HStack(spacing: 22) {
            Image(systemName: icon).font(.system(size: 34, weight: .medium)).foregroundStyle(.pink).frame(width: 52)
            Text(title).font(.system(size: 29, weight: .semibold)).lineLimit(2)
                .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "chevron.right").font(.system(size: 18, weight: .semibold)).foregroundStyle(.white.opacity(0.4))
        }.padding(.horizontal, 26).frame(maxWidth: .infinity, minHeight: 132, alignment: .leading)
    }
    static func icon(_ id: String) -> String {
        switch id {
        case "drama-and-soaps": "theatermasks"
        case "films": "film"
        case "comedy": "face.smiling"
        case "documentaries": "doc.text.image"
        case "sport": "sportscourt"
        case "news": "newspaper"
        case "entertainment": "sparkles.tv"
        case "music": "music.note"
        case "food": "fork.knife"
        case "lifestyle": "house"
        case "history": "clock.arrow.circlepath"
        case "science-and-nature": "leaf"
        case "arts": "paintpalette"
        case "archive": "archivebox"
        default: "play.rectangle"
        }
    }
}
/// BBC sub-genres that have their own category listing, checked against ibl.api.bbc.co.uk (Dec 2026). Others seen
/// on programmes (soaps, politics, childrens-*) return 404 as listings, so they aren't offered.
enum CategorySubGenres {
    struct SubGenre: Identifiable, Hashable { let id: String; let title: String }
    static func of(_ category: String?) -> [SubGenre] {
        switch category {
        case "drama-and-soaps":
            [.init(id: "drama-crime", title: "Crime Drama"), .init(id: "drama-classic-and-period", title: "Classic & Period Drama"),
             .init(id: "drama-sci-fi-and-fantasy", title: "Sci-Fi & Fantasy Drama")]
        case "comedy":
            [.init(id: "comedy-sitcoms", title: "Sitcoms"), .init(id: "comedy-stand-up", title: "Stand-Up Comedy"),
             .init(id: "comedy-panel-shows", title: "Comedy Panel Shows")]
        case "documentaries":
            [.init(id: "documentaries-history", title: "History"), .init(id: "documentaries-science-and-nature", title: "Science & Nature"),
             .init(id: "documentaries-arts", title: "Arts"), .init(id: "documentaries-life-stories", title: "Life Stories"),
             .init(id: "documentaries-crime-and-justice", title: "Crime & Justice"), .init(id: "documentaries-music", title: "Music")]
        default: []
        }
    }
}
struct ProgrammePage: View {
    let title: String
    let category: String?
    let letter: String?
    @ObservedObject var catalogue: CatalogueStore
    @ObservedObject var library: Library
    /// Category pages only: "A–Z" (BBC's default order) or "Recently added" (newest on iPlayer first).
    @State private var sort = "A–Z"
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                Text(title).font(.system(size: 48, weight: .bold))
                if category != nil {
                    BeebNavigationSegments(title: "Sort by", options: ["A–Z", "Recently added"], selection: $sort)
                        .frame(width: 620)
                    let subGenres = CategorySubGenres.of(category)
                    if !subGenres.isEmpty {
                        ScrollView(.horizontal) {
                            HStack(spacing: 18) {
                                ForEach(subGenres) { sub in
                                    NavigationLink { ProgrammePage(title: sub.title, category: sub.id, letter: nil, catalogue: catalogue, library: library) } label: {
                                        Text(sub.title).font(.system(size: 24, weight: .semibold)).padding(.horizontal, 8)
                                    }.buttonStyle(.bordered).buttonBorderShape(.capsule).rememberSidebarFocus()
                                }
                            }.padding(.vertical, 12).padding(.horizontal, 8)
                        }.scrollClipDisabled().focusSection()
                    }
                }
                // A new list per sort order, so a sort change never mixes pages of the two orders.
                ProgrammePageGrid(category: category, letter: letter, sort: category == nil ? nil : (sort == "Recently added" ? "recent" : "title"),
                                  catalogue: catalogue, library: library).id(sort)
            }.padding(60)
        }.beebPageBackground()
        .onExitCommand { dismiss() }
    }
}
private struct ProgrammePageGrid: View {
    let category: String?
    let letter: String?
    let sort: String?
    @ObservedObject var catalogue: CatalogueStore
    @ObservedObject var library: Library
    @StateObject private var page = ContinuousCatalogueStore()
    var body: some View {
        VStack(alignment: .leading, spacing: 28) {
            if page.count > 0 { Text("\(page.count) programmes").font(.callout).foregroundStyle(.secondary) }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: CardMetrics.row), spacing: 28)], spacing: 30) {
                ForEach(Array(page.shows.enumerated()), id: \.element.id) { position, show in
                    NavigationLink { CatalogueShowView(show: show, catalogue: catalogue, library: library) } label: { ShowCard(show: show) }.buttonStyle(ProgrammeCardStyle()).rememberSidebarFocus().programmeMenu(show, library: library)
                        .task {if position >= page.shows.count-6 {await page.next(category:category,letter:letter,sort:sort)}}
                }
            }
            if page.loading {ProgressView()}
            if let error = page.error {
                Text(error).font(.callout).foregroundStyle(.orange)
                Button("Retry") {Task {await page.next(category:category,letter:letter,sort:sort)}}
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
        .task {await page.next(category:category,letter:letter,sort:sort)}
    }
}
/// Give the image a finite proposal before scaledToFill; intrinsic artwork sizes
/// must never determine a row's card width or its focus outline.
struct ProgrammeThumbnail: View {
    let url: URL?
    let uhd: Bool
    var hdr = false
    var body: some View {
        Color.clear.aspectRatio(16 / 9, contentMode: .fit)
            .overlay {
                GeometryReader { geometry in
                    AsyncImage(url: url) { $0.resizable().scaledToFill() } placeholder: {
                        Rectangle().fill(.gray.opacity(0.15)).overlay(Image(systemName: "play.tv").font(.largeTitle))
                    }.frame(width: geometry.size.width, height: geometry.size.height).clipped()
                }
            }.clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(alignment: .topTrailing) { if uhd { UHDListedBadge(hdr: hdr).padding(10) } }
    }
}
struct ProgrammeCardStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { ProgrammeCardSurface(content: configuration.label, pressed: configuration.isPressed) }
}
// no slab/outline; focused card lifts, others dim slightly.
private struct ProgrammeCardSurface<Content: View>: View {
    let content: Content
    let pressed: Bool
    @Environment(\.isFocused) private var focused
    var body: some View {
        content
            .background(Color.white.opacity(focused ? 0.12 : 0), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .opacity(focused ? 1 : 0.82)
            .scaleEffect(pressed ? 0.98 : focused ? 1.06 : 1)
            .shadow(color: .black.opacity(focused ? 0.55 : 0), radius: 26, y: 14)
            .animation(.easeOut(duration: 0.18), value: focused)
            .focusEffectDisabled().zIndex(focused ? 1 : 0)
    }
}
private struct HomeProgrammeCard: View {
    let show: CatalogueShow
    let poster: Bool
    var body: some View {
        if poster {
            AsyncImage(url: show.portraitImage) { phase in
                if let image = phase.image { image.resizable().scaledToFill() }
                else { ZStack { Color(white: 0.12); Text(show.title).font(.title3).multilineTextAlignment(.center).padding(24) } }
            }.frame(width: 260, height: 390).clipped().cornerRadius(12)
                .overlay(alignment: .topLeading) { if let label = show.editorialLabel { CardBadge(text: label, background: .pink).padding(10) } }
                .accessibilityLabel(show.title)
        } else { ShowCard(show: show) }
    }
}
struct ShowCard: View {
    let show: CatalogueShow
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ProgrammeThumbnail(url: show.image, uhd: show.uhdListed == true, hdr: show.hdrListed == true)
                .overlay(alignment: .topLeading) { if let label = show.editorialLabel { CardBadge(text: label, background: .pink).padding(10) } }
            Text(show.title).cardTitle().lineLimit(2)
                .frame(maxWidth: .infinity, minHeight: 64, maxHeight: 64, alignment: .topLeading)
            if let detail = show.cardDetail {
                Text(detail).cardDetail().foregroundStyle(.secondary).lineLimit(1)
            }
        }.padding(14).frame(maxWidth: .infinity, alignment: .leading)
    }
}
@MainActor final class ShowState: ObservableObject {
    @Published var show: CatalogueShow?
    @Published var seriesID = ""
    @Published var selection: Programme?
    @Published var error: String?
    @Published var retry = 0
    /// The next detail sheet should start playing at once (Play/Pause on a card).
    var playOnOpen = false
    /// The episode grid lists the newest episode first by default; the toggle restores oldest first.
    @Published var newestFirst = true

    // Sorting a long show's episodes is expensive, and the view's body runs on every focus move, so the grouped
    // series and each series' oldest-first order are computed once per episode list, not on every redraw.
    private var cacheKey = ""
    private var cachedSeries: [CatalogueSeries] = []
    private var cachedNewestSeries: [CatalogueSeries] = []
    private var cachedSeriesOfEpisode: [String: String] = [:]
    private var cachedOrder: [String: [CatalogueEpisode]] = [:]
    private func refresh(_ show: CatalogueShow) {
        let key = "\(show.id)|\(show.indexedAt?.timeIntervalSince1970 ?? 0)|\(show.episodes.count)|\(show.episodes.first?.id ?? "")|\(show.episodes.last?.id ?? "")"
        guard key != cacheKey else { return }
        cacheKey = key
        let merged = EpisodeSequence.mergedSeries(show.series)
        cachedSeries = EpisodeSequence.orderedSeries(merged)
        cachedNewestSeries = EpisodeSequence.orderedSeries(merged, newestFirst: true)
        cachedSeriesOfEpisode = [:]
        for series in cachedSeries { for episode in series.episodes where cachedSeriesOfEpisode[episode.id] == nil { cachedSeriesOfEpisode[episode.id] = series.id } }
        cachedOrder = [:]
    }
    /// Oldest series first, extras after their series.
    func series(of show: CatalogueShow) -> [CatalogueSeries] { refresh(show); return cachedSeries }
    /// The series tabs, in the episode sort's direction: newest series leftmost under Newest first.
    func tabs(of show: CatalogueShow) -> [CatalogueSeries] { refresh(show); return newestFirst ? cachedNewestSeries : cachedSeries }
    func seriesIDOfEpisode(_ episodeID: String, in show: CatalogueShow) -> String? { refresh(show); return cachedSeriesOfEpisode[episodeID] }
    /// Oldest first (series order, episode position, then date), as EpisodeSequence.ordered.
    func episodes(of series: CatalogueSeries, in show: CatalogueShow) -> [CatalogueEpisode] {
        refresh(show)
        if let hit = cachedOrder[series.id] { return hit }
        let ordered = EpisodeSequence.ordered(series.episodes)
        cachedOrder[series.id] = ordered
        return ordered
    }
}
struct CatalogueShowView: View {
    let show: CatalogueShow
    @ObservedObject var catalogue: CatalogueStore
    @ObservedObject var library: Library
    var preferUHDSeries = false
    /// Start playing the "watch target" (resume / next / first episode) as soon as the page has loaded:
    /// used by the home hero's Play button.
    var autoPlay = false
    @State private var autoPlayDone = false
    @StateObject private var state = ShowState()
    @StateObject private var bookmarkFocus = BookmarkFocusDestination()
    @State private var episodeColumns = 5
    @FocusState private var focusedEpisode: String?
    @FocusState private var playButtonFocused: Bool
    /// Set once the viewer sorts or picks a series: from then on focus follows the grid.
    @State private var gridFocusRequested = false
    @EnvironmentObject private var history: WatchHistory
    /// False while this page sits in a hidden kept tab (Settings › Remember place in each tab); always true otherwise.
    @Environment(\.beebTabActive) private var tabActive
    @Environment(\.beebFocusMemory) private var focusMemory
    /// What the big button should open: resume the part-watched episode, the next one after a finished one,
    /// or the first episode of the selected series tab (the leftmost tab, so the newest series under Newest first),
    /// so it always matches the grid below.
    private var watchTarget: (label: String, programme: Programme, subtitle: String)? {
        if let target = historyTarget { return target }
        // The selected tab's first episode in story order, whichever way the grid is sorted (Newest first lists
        // it last), and only one this profile can play.
        guard let first = playableEpisodes(of: selectedSeriesID).first else { return nil }
        return ("Start watching", first.programme, first.subtitle)
    }
    /// Resume the part-watched episode, or the next one after a finished one, from viewing history.
    private var historyTarget: (label: String, programme: Programme, subtitle: String)? {
        guard let record = history.records.first(where: { $0.id == current.id }) else { return nil }
        if !record.completed { return ("Resume", record.episode.programme, record.episode.subtitle) }
        if let next = record.nextEpisode { return ("Next episode", next.programme, next.subtitle) }
        return nil
    }
    var current: CatalogueShow { state.show ?? show }
    /// "BBC One · 3 series · 24 episodes · Drama, Crime"
    private var headerMetadata: String {
        var parts: [String] = []
        if !current.channel.isEmpty { parts.append(current.channel) }
        let seriesCount = orderedSeries.count, episodeCount = current.episodes.count
        if seriesCount > 1 { parts.append("\(seriesCount) series") }
        if episodeCount > 1 { parts.append("\(episodeCount) episodes") }
        let categories = current.categories.prefix(2).joined(separator: ", ")
        if !categories.isEmpty { parts.append(categories) }
        return parts.joined(separator: " · ")
    }
    private var headerImage: URL? {
        guard let url = current.image else { return nil }
        let text = url.absoluteString.replacingOccurrences(of: "/640x360/", with: "/1920x1080/").replacingOccurrences(of: "/960x540/", with: "/1920x1080/")
        return URL(string: text) ?? url
    }
    var orderedSeries: [CatalogueSeries] { state.series(of: current) }
    var seriesTabs: [CatalogueSeries] { state.tabs(of: current) }
    /// The chosen tab; until one is chosen, the series holding the Resume/Next episode, else the first tab.
    var selectedSeriesID: String? {
        if !state.seriesID.isEmpty, orderedSeries.contains(where: { $0.id == state.seriesID }) { return state.seriesID }
        if let target = historyTarget, let id = state.seriesIDOfEpisode(target.programme.id, in: current) { return id }
        return seriesTabs.first?.id
    }
    /// A series' episodes oldest first, without those a kids profile can't play (BBC guidance).
    private func playableEpisodes(of seriesID: String?) -> [CatalogueEpisode] {
        guard let group = orderedSeries.first(where: { $0.id == seriesID }) else { return [] }
        let episodes = state.episodes(of: group, in: current)
        return ProfileStore.shared.kidsMode ? episodes.filter { ($0.programme.guidance ?? "").isEmpty } : episodes
    }
    var selectedEpisodes: [CatalogueEpisode] {
        let episodes = playableEpisodes(of: selectedSeriesID)
        return state.newestFirst ? episodes.reversed() : episodes
    }
    /// Series tabs and the sort button sit between the header and the grid; Up must reach them rather than jump to Saved.
    var hasControlsAboveGrid: Bool { orderedSeries.count > 1 || selectedEpisodes.count > 1 }
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        // Worked out once per redraw (it filters and reverses the tab's list) rather than at every use below.
        let episodes = selectedEpisodes
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                VStack(alignment: .leading, spacing: 24) {   // header over the programme artwork
                    HStack {
                        Text(current.title).font(.system(size: 60, weight: .bold)).lineLimit(2); Spacer()
                        ProgrammeBookmarkButton(show: current, library: library)
                            .background(BookmarkFocusAnchor(destination: bookmarkFocus))
                    }.focusSection()
                    if !headerMetadata.isEmpty {
                        Text(headerMetadata).font(.system(size: 26, weight: .medium)).foregroundStyle(.white.opacity(0.8)).lineLimit(1)
                    }
                    Text(current.summary).font(.system(size: 28)).foregroundStyle(.white.opacity(0.85)).lineLimit(4)
                        .frame(maxWidth: 1100, alignment: .leading)
                    if let target = watchTarget {   // Start watching / Resume
                        HStack(spacing: 28) {
                            Button { state.playOnOpen = true; state.selection = target.programme } label: {
                                HStack(spacing: 14) { Image(systemName: "play.fill"); Text(target.label) }
                            }.buttonStyle(PrimaryPlayButtonStyle()).focused($playButtonFocused)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(target.label == "Resume" ? "Continue" : target.label).font(.system(size: 22)).foregroundStyle(.secondary)
                                Text(target.subtitle).font(.system(size: 30, weight: .semibold)).lineLimit(1)
                            }
                        }.padding(.vertical, 8)
                            // Full width, so Down from Saved (top right) lands here rather than on the tabs or the
                            // right-hand sort button below, and Up from any tab or episode column comes back to it.
                            .frame(maxWidth: .infinity, alignment: .leading).focusSection()
                    }
                }.frame(maxWidth: .infinity, minHeight: 400, alignment: .bottomLeading)
                    .background { CinematicBackdrop(url: headerImage).padding(.horizontal, -60).padding(.top, -60) }
                if state.show == nil && state.error == nil { ProgressView("Getting series and episodes…") }
                if let error = state.error { Text(error).foregroundStyle(.orange); Button("Retry") { state.retry += 1 } }
                if orderedSeries.count > 1 {
                    ScrollView(.horizontal) {
                        HStack(spacing: 20) {
                            ForEach(seriesTabs) { series in
                                Button(series.title) { state.seriesID = series.id; gridFocusRequested = true }
                                    .buttonStyle(SeriesTabStyle(selected: selectedSeriesID == series.id))
                            }
                        }.padding(.vertical, 30).padding(.horizontal, 24)
                    }.scrollClipDisabled().padding(.horizontal, -24).focusSection()   // Up from any episode lands here
                }
                if !episodes.isEmpty {   // section header: count on the left, a quiet sort toggle on the right
                    HStack(alignment: .center, spacing: 24) {
                        Text("Episodes · \(episodes.count)").font(.title2).bold().lineLimit(1)
                        Spacer()
                        if episodes.count > 1 {
                            // Secondary (white outline) so Resume stays the only pink button on the page.
                            Button { state.newestFirst.toggle(); gridFocusRequested = true } label: {
                                Label(state.newestFirst ? "Newest first" : "Oldest first", systemImage: "arrow.up.arrow.down")
                            }.buttonStyle(OutlinedActionButtonStyle())
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).focusSection()   // Up from the first row lands here
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: CardMetrics.row), spacing: 36)], spacing: 30) {  // 4 columns (3 in sidebar layout)
                    // Every episode of the tab in one grid; it's lazy, so cards and artwork are built only as they scroll in.
                    ForEach(episodes) { episode in
                        Button { state.playOnOpen = false; state.selection = episode.programme } label: { ProgrammeCard(programme: episode.programme, progress: history.progress(for: episode.id)) }.buttonStyle(ProgrammeCardStyle()).focused($focusedEpisode, equals: episode.id)
                            .onPlayPauseCommand { state.playOnOpen = true; state.selection = episode.programme }   // Play/Pause plays
                            .contextMenu {
                                let watched = history.progress(for: episode.id)?.completed == true
                                Button("Play", systemImage: "play.fill") { state.playOnOpen = true; state.selection = episode.programme }
                                Button(watched ? "Mark unwatched" : "Mark watched", systemImage: watched ? "checkmark.circle.fill" : "checkmark.circle") {
                                    history.setWatched(episode.id, !watched)
                                }
                                Button(library.contains(current) ? "Remove programme from Saved" : "Save programme",
                                       systemImage: library.contains(current) ? "bookmark.slash" : "bookmark") { library.toggle(current) }
                            }
                    }
                }
                .focusSection()   // Down from the right-hand sort button enters the grid even above an empty column
                .background {
                    GeometryReader { geometry in
                        Color.clear.onAppear { episodeColumns = max(1, Int((geometry.size.width + 36) / 416)) }
                            .onChange(of: geometry.size.width) { _, width in episodeColumns = max(1, Int((width + 36) / 416)) }
                    }
                }
                .background(alignment: .top) {
                    // Only with nothing between the grid and Saved: the full-width Start watching / Resume row, when
                    // there is one, is where Up from the first row belongs.
                    WideBookmarkFocusGuide(destination: bookmarkFocus, enabled: !hasControlsAboveGrid && watchTarget == nil && episodes.prefix(episodeColumns).contains { $0.id == focusedEpisode })
                        .frame(height: 24).offset(y: -26)
                }
                if state.show != nil && episodes.isEmpty { Text("No episodes are currently available.").foregroundStyle(.secondary) }
            }.padding(60)
        }.task(id: state.retry) {
            state.error = nil
            // Show the last known copy straight away, then swap in the refreshed one.
            if state.show == nil, let cached = await catalogue.cachedCopy(show), !Task.isCancelled { state.show = cached }
            do {
                state.show = try await catalogue.open(show)
                if preferUHDSeries && state.seriesID.isEmpty {
                    state.seriesID = orderedSeries.last(where: { $0.episodes.contains { $0.programme.uhdListed == true } })?.id ?? ""
                }
            } catch { if !Task.isCancelled && state.show == nil { state.error = error.localizedDescription } }
            // Not from a tab that was switched away from while the page loaded: the player would open over another tab.
            if autoPlay, !autoPlayDone, tabActive, !Task.isCancelled, state.show != nil, let target = watchTarget {
                autoPlayDone = true
                state.playOnOpen = true
                state.selection = target.programme
            }
        }.defaultFocus($focusedEpisode, watchTarget == nil ? episodes.first?.id : nil)
        .task(id: episodes.first?.id) {
            guard let first = selectedEpisodes.first?.id else { return }
            do { try await Task.sleep(nanoseconds: 150_000_000) } catch { return }
            // Land on the primary action (Start watching / Resume), as the Apple TV app and Netflix do; after
            // sorting or choosing a series, land on the first episode shown.
            if watchTarget != nil && !gridFocusRequested { playButtonFocused = true } else { focusedEpisode = first }
        }.beebPageBackground()
        .sheet(item: $state.selection, onDismiss: { state.playOnOpen = false }) { DetailView(programme: $0, show: current, library: library, playImmediately: state.playOnOpen) }
        .onExitCommand { dismiss() }
        // Closing the sidebar opened from this page (Left at its edge) brings focus back to the same episode or button.
        .onChange(of: focusedEpisode) { _, episode in
            if let episode {
                let target = $focusedEpisode
                focusMemory?.remember { target.wrappedValue = episode }
            }
        }
        .onChange(of: playButtonFocused) { _, focused in
            if focused {
                let target = $playButtonFocused
                focusMemory?.remember { target.wrappedValue = true }
            }
        }
    }
}
struct SavedProgrammes: View {
    @ObservedObject var catalogue: CatalogueStore
    @ObservedObject var library: Library
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                Label("Saved programmes", systemImage: "bookmark.fill").font(.largeTitle).bold()
                if let warning = library.migrationWarning { Text(warning).foregroundStyle(.orange).font(.callout) }
                if library.saved.isEmpty { Text("Save a programme to follow all of its series and episodes here.").foregroundStyle(.secondary) }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: CardMetrics.row), spacing: 28)], spacing: 30) {
                    ForEach(library.saved) { show in
                        NavigationLink { CatalogueShowView(show: show, catalogue: catalogue, library: library) } label: { ShowCard(show: show) }.buttonStyle(ProgrammeCardStyle()).rememberSidebarFocus().programmeMenu(show, library: library)
                    }
                }
            }.padding(60)
        }.task { await library.migrate(); await library.refreshArtwork() }
    }
}
@MainActor final class LiveState: ObservableObject {
    @Published var channels: [LiveChannel] = []
    @Published var error: String?
    @Published var retry = 0
    @Published var playing = false
}
struct LiveView: View {
    var launch: LiveLaunch? = nil
    var library: Library? = nil
    @State private var selectedChannel: String?
    @State private var guides: [String: ChannelFeatured] = [:]
    @State private var detail: Programme?
    @FocusState private var stripFocus: String?
    @AppStorage("offerLiveFromStart") private var offerFromStart = false
    @State private var askFromStart: LiveChannel?
    /// Ask "from the start or live?" when that's enabled and the programme has been on for over a minute.
    private func play(_ channel: LiveChannel, fromStart: Bool? = nil) {
        if fromStart == nil, offerFromStart, let start = channel.current?.start, Date().timeIntervalSince(start) > 60 {
            askFromStart = channel; return
        }
        playback.startLive(channel, fromStart: fromStart ?? false) { state.playing = true }
    }
    private var currentChannelID: String? { selectedChannel ?? state.channels.filter { !profileStore.kidsMode || Self.kidsChannels.contains($0.id) }.first?.id }
    @ObservedObject private var profileStore = ProfileStore.shared
    private static let kidsChannels: Set<String> = ["cbbc", "cbeebies"]
    @Environment(\.scenePhase) private var phase
    /// False while Channels is a hidden kept tab (Settings › Remember place in each tab); always true otherwise.
    @Environment(\.beebTabActive) private var tabActive
    @StateObject private var state = LiveState()
    @StateObject private var playback = PlaybackModel()
    @EnvironmentObject private var history: WatchHistory
    @AppStorage("liveMode") private var liveMode = "Channels"
    @ObservedObject private var favourites = FavouriteChannels.shared
    /// Favourite channels first (in the profile's order), then the rest.
    private var visibleChannels: [LiveChannel] {
        favourites.ordered(state.channels.filter { !profileStore.kidsMode || Self.kidsChannels.contains($0.id) }) { $0.id }
    }
    @ViewBuilder private var header: some View {
        // Leading edge, directly beneath the navigation button: Down reaches it from the top-left
        // corner and Down again enters the page. It stays put when the mode changes.
        BeebNavigationSegments(title: "Live view", options: ["Channels", "Guide"], selection: $liveMode).frame(width: 520)
        if state.channels.isEmpty && state.error == nil { ProgressView("Getting channels…") }
        if let error = state.error { Text(error).foregroundStyle(.orange); Button("Retry channels") { state.retry += 1 } }
        if let error = playback.error { Text(error).foregroundStyle(.orange) }
        if playback.loading { HStack { ProgressView("Connecting to live channel…"); Button("Cancel") { playback.stop() } } }
    }
    @ViewBuilder private var channelsPage: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 30) {
                header
                // channel strip
                ScrollView(.horizontal) {
                    HStack(spacing: 6) {
                        ForEach(visibleChannels) { channel in
                            Button { play(channel) } label: {
                                Text(ChannelWordmark.style(id: channel.id, title: channel.title).label)
                                    .overlay(alignment: .topTrailing) {
                                        if favourites.contains(channel.id) {
                                            Image(systemName: "star.fill").font(.system(size: 14)).foregroundStyle(.yellow).offset(x: 10, y: -6)
                                                .accessibilityLabel("Favourite")
                                        }
                                    }
                            }.buttonStyle(ChannelStripStyle(id: channel.id, title: channel.title, selected: currentChannelID == channel.id))
                                .focused($stripFocus, equals: channel.id).disabled(playback.loading)
                                .contextMenu {
                                    Button(favourites.contains(channel.id) ? "Remove from Favourites" : "Add to Favourites",
                                           systemImage: favourites.contains(channel.id) ? "star.slash" : "star") { favourites.toggle(channel.id) }
                                }
                        }
                    }.padding(.vertical, 20).padding(.horizontal, 8)
                }.scrollClipDisabled().focusSection()
                if let channel = visibleChannels.first(where: { $0.id == currentChannelID }) {
                    let guide = guides[channel.id]
                    let hide = profileStore.kidsMode
                    ScrollView(.horizontal) {
                        LazyHStack(alignment: .top, spacing: 40) {
                            Button { play(channel) } label: { OnNowCard(channel: channel) }
                                .buttonStyle(ProgrammeCardStyle()).disabled(playback.loading)
                            ForEach((guide?.featured ?? []).filter { !hide || ($0.programme.guidance ?? "").isEmpty }) { episode in
                                Button { detail = episode.programme } label: { GuideCard(programme: episode.programme, width: CardMetrics.row) }
                                    .buttonStyle(ProgrammeCardStyle())
                            }
                        }.padding(.vertical, 24).padding(.horizontal, 8)
                    }.scrollClipDisabled().focusSection()
                    if guide == nil { ProgressView("Getting \(channel.title) programmes…") }
                    ForEach(guide?.rows ?? []) { row in
                        let episodes = row.episodes.filter { !hide || ($0.programme.guidance ?? "").isEmpty }
                        if !episodes.isEmpty {
                            VStack(alignment: .leading, spacing: 8) {
                                Text(row.title).font(.system(size: 34, weight: .bold))
                                ScrollView(.horizontal) {
                                    LazyHStack(alignment: .top, spacing: 36) {
                                        ForEach(episodes) { episode in
                                            Button { detail = episode.programme } label: { GuideCard(programme: episode.programme, width: CardMetrics.row) }
                                                .buttonStyle(ProgrammeCardStyle())
                                        }
                                    }.padding(.vertical, 20).padding(.horizontal, 8)
                                }.scrollClipDisabled()
                            }.focusSection()
                        }
                    }
                }
            }.padding(.horizontal, 60).padding(.vertical, 30)
        }.onChange(of: stripFocus) { _, id in if let id { selectedChannel = id } }
        .task(id: currentChannelID) {
            guard let id = currentChannelID, guides[id]?.stale ?? true else { return }
            guides[id] = await ChannelGuideAPI.load(id)
        }
    }
    var body: some View {
        Group {
            if liveMode == "Guide" {
                // The guide scrolls itself, keeping its programme panel in view.
                VStack(alignment: .leading, spacing: 24) {
                    header
                    ChannelGuideView(channels: visibleChannels,
                                     additionalStreams: profileStore.kidsMode ? [] : AdditionalLiveStream.all,
                                     playLive: { play($0) },
                                     playStream: { stream in playback.startAdditional(stream) { state.playing = true } },
                                     playEpisode: { programme in
                                         if profileStore.kidsMode && !(programme.guidance ?? "").isEmpty {
                                             state.error = "This programme isn't available on a kids profile."; return
                                         }
                                         playback.start(programme, history: history) { state.playing = true }
                                     })
                }.padding(.horizontal, 60).padding(.top, 24)
            } else {
                channelsPage
            }
        }
        .sheet(item: $detail) { programme in if let library { DetailView(programme: programme, library: library) } }
        .confirmationDialog(askFromStart.map { $0.current?.title ?? $0.title } ?? "",
                            isPresented: Binding(get: { askFromStart != nil }, set: { if !$0 { askFromStart = nil } }), titleVisibility: .visible) {
            if let channel = askFromStart {
                Button("Watch from the start" + (channel.current?.start.map { " (" + $0.formatted(date: .omitted, time: .shortened) + ")" } ?? "")) { play(channel, fromStart: true) }
                Button("Watch live") { play(channel, fromStart: false) }
                Button("Cancel", role: .cancel) {}
            }
        }
        .task(id: "\(state.retry)-\(phase)-\(state.playing)-\(tabActive)") {
            guard phase == .active, !state.playing, tabActive else { return }
            #if DEBUG
            if ProcessInfo.processInfo.environment["BEEB_LIVE_ROUTE_VALIDATE"] == "1" || ProcessInfo.processInfo.environment["BEEB_UI_PREVIEW"] == "review" { return }
            #endif
            state.error = nil
            do {
                let api = DiscoveryAPI()
                if state.channels.isEmpty { state.channels = try await api.channels() }
                while !Task.isCancelled {
                    let channels = await api.nowPlaying(state.channels)
                    try Task.checkCancellation(); state.channels = channels
                    try await Task.sleep(nanoseconds: 60_000_000_000)
                }
            } catch { if !Task.isCancelled { state.error = error.localizedDescription } }
        }.task(id: launch?.id) {
            guard let launch else { return }
            if profileStore.kidsMode && !Self.kidsChannels.contains(launch.channelID) { state.error = "This channel isn't available on a kids profile."; return }
            // Allow an existing episode cover to dismiss before the Live page presents.
            do {
                try await Task.sleep(nanoseconds: 400_000_000)
                let wanted = RegionalChannels.resolve(LiveChannel(id: launch.channelID, title: "")).id
                var channel = state.channels.first { $0.id == wanted || $0.id == launch.channelID }
                if channel == nil, let known = LiveShelfChannel.defaults.first(where: { $0.id == launch.channelID }) {
                    channel = LiveChannel(id: known.id, title: known.title)
                }
                if channel == nil { channel = try await DiscoveryAPI().channels().first { $0.id == launch.channelID } }
                try Task.checkCancellation()
                guard let channel else { state.error = "This channel is not currently available."; return }
                play(channel)
            } catch { if !Task.isCancelled { state.error = error.localizedDescription } }
        }.fullScreenCover(isPresented: $state.playing, onDismiss: { playback.stop() }) { PlaybackScreen(model: playback) }
        .onDisappear { if !state.playing { playback.stop() } }
        // A hidden kept tab: as if it had disappeared, so a channel still connecting can't open the player later.
        .onChange(of: tabActive) { _, active in if !active && !state.playing { playback.stop() } }
    }
}
struct SettingsView: View {
    @ObservedObject private var favourites = FavouriteChannels.shared
    @Environment(\.beebOpenSidebar) private var openSidebar
    @Environment(\.beebFocusNavigation) private var focusNavigation
    @ObservedObject var catalogue: CatalogueStore
    @AppStorage("display4KUHDCategory") private var display4KUHDCategory = true
    @AppStorage("offerLiveFromStart") private var offerLiveFromStart = false
    @AppStorage("autoplayNextEpisode") private var autoplayNextEpisode = true
    @AppStorage(TabPlace.settingKey) private var rememberTabPlace = false
    @AppStorage("homescreenLayout") private var homescreenLayout = "Modern"
    @AppStorage("modernNavigation") private var modernNavigation = "Sidebar"
    @AppStorage("bbcOneRegion") private var bbcOne = "bbc_one_london"
    @AppStorage("bbcTwoRegion") private var bbcTwo = "bbc_two_england"
    @AppStorage(TopShelfShared.sourceKey, store: TopShelfShared.defaults) private var topShelfSource = TopShelfSource.fallback.rawValue
    @ObservedObject private var profileStore = ProfileStore.shared
    @AppStorage(BeebSyncSettings.urlKey) private var syncURL = ""
    @AppStorage(BeebSyncSettings.secretKey) private var syncSecret = ""
    @State private var syncStatus = ""
    @State private var editingProfile: String?        // nil = add a new profile
    @State private var showProfileEditor = false
    @State private var settingPIN = false
    private var startupChoices: [String] { ["last"] + profileStore.profiles.map(\.id) + ["ask"] }
    private func startupLabel(_ value: String) -> String {
        value == "last" ? "Last used" : value == "ask" ? "Ask" : profileStore.name(value)
    }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 30) {
                Text("Settings").font(.system(size: 56, weight: .bold))
                VStack(alignment: .leading, spacing: 16) {
                    Text("Profiles").font(.system(size: 32, weight: .bold))
                    Text("Each person has their own Continue Watching and Saved list.").font(.system(size: 22)).foregroundStyle(.secondary)
                    ScrollView(.horizontal) {
                        HStack(spacing: 28) {
                            ForEach(profileStore.profiles) { profile in
                                Button { editingProfile = profile.id; showProfileEditor = true } label: {
                                    ProfileAvatar(name: profile.name, current: profile.id == profileStore.current, size: 130)
                                }.buttonStyle(ProgrammeCardStyle())
                            }
                            Button { editingProfile = nil; showProfileEditor = true } label: {
                                VStack(spacing: 12) {
                                    Image(systemName: "plus").font(.system(size: 50, weight: .semibold))
                                        .frame(width: 130, height: 130).background(Circle().fill(.white.opacity(0.12)))
                                    Text("Add").font(.system(size: 24, weight: .semibold))
                                }.padding(16)
                            }.buttonStyle(ProgrammeCardStyle())
                        }.padding(.vertical, 16).padding(.horizontal, 8)
                    }.scrollClipDisabled()
                    Text("Select a profile to rename it, switch to it, make it a kids profile or remove it.").font(.system(size: 22)).foregroundStyle(.secondary)
                    HStack(spacing: 24) {
                        Button(profileStore.kidsPIN.isEmpty ? "Set kids PIN" : "Change kids PIN") { settingPIN = true }
                        if !profileStore.kidsPIN.isEmpty { Button("Remove kids PIN") { profileStore.kidsPIN = "" } }
                        Text(profileStore.kidsPIN.isEmpty ? "No PIN: anyone can switch away from a kids profile."
                                                          : "The PIN is needed to leave a kids profile. With household sync it applies on every Apple TV.")
                            .font(.system(size: 22)).foregroundStyle(.secondary)
                    }
                    Text("On launch").font(.system(size: 24, weight: .semibold)).foregroundStyle(.secondary).padding(.top, 8)
                    ScrollView(.horizontal) {
                        BeebNavigationSegments(title: "Profile on launch", options: startupChoices.map(startupLabel), selection: Binding(
                            get: { startupLabel(profileStore.startup) },
                            set: { label in if let value = startupChoices.first(where: { startupLabel($0) == label }) { profileStore.startup = value } }))
                            .frame(width: CGFloat(startupChoices.count) * 220)
                            .padding(.vertical, 12).padding(.horizontal, 4)
                    }.scrollClipDisabled()
                }.padding(32).frame(maxWidth: .infinity, alignment: .leading)
                    .background(.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 24))
                    .focusSection()   // Down from the menu bar lands in this section even though its first control is at the far left
                    .fullScreenCover(isPresented: $settingPIN) {
                        PINPadView(title: "Choose a 4-digit kids PIN", validate: nil) { pin in
                            if let pin { profileStore.kidsPIN = pin }
                            settingPIN = false
                        }
                    }
                    .fullScreenCover(isPresented: $showProfileEditor) {
                        ProfileEditView(profileID: editingProfile) { showProfileEditor = false }
                    }
                VStack(alignment: .leading, spacing: 16) {
                    Text("Household sync").font(.system(size: 32, weight: .bold))
                    Text("Optional. Shares profiles, Continue Watching and Saved between your Apple TVs through a sync server you run, for example the Home Assistant AppDaemon app. Leave the URL empty to keep everything on this Apple TV.")
                        .font(.system(size: 22)).foregroundStyle(.secondary)
                    TextField("Server URL, e.g. http://homeassistant.local:5050/api/appdaemon/beeb_history", text: $syncURL).frame(width: 1200)
                    SecureField("Key", text: $syncSecret).frame(width: 1200)
                    HStack(spacing: 24) {
                        Button("Test connection") { Task { syncStatus = await BeebSyncClient.test() } }
                        Text(syncStatus).font(.system(size: 22)).foregroundStyle(.secondary)
                    }
                }.padding(32).frame(maxWidth: .infinity, alignment: .leading)
                    .background(.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 24))
                    .focusSection()
                    .onChange(of: syncURL) { _, _ in profileStore.scheduleSync(); NotificationCenter.default.post(name: ProfileStore.changed, object: nil) }
                    .onChange(of: syncSecret) { _, _ in profileStore.scheduleSync(); NotificationCenter.default.post(name: ProfileStore.changed, object: nil) }
                VStack(alignment: .leading, spacing: 24) {
                    Text("Homescreen Layout").font(.system(size: 32, weight: .bold))
                    BeebNavigationSegments(title: "Homescreen Layout", options: ["Modern", "Classic"], selection: $homescreenLayout)
                        .frame(width: 520).accessibilityIdentifier("HomescreenLayoutPicker")
                    if homescreenLayout == "Modern" {
                        Text("Navigation").font(.system(size: 24, weight: .semibold)).foregroundStyle(.secondary)
                        BeebNavigationSegments(title: "Modern Navigation", options: ["Topbar", "Sidebar"], selection: $modernNavigation)
                            .frame(width: 520).accessibilityIdentifier("ModernNavigationPicker")
                    }
                }.padding(32).frame(maxWidth: .infinity, alignment: .leading)
                    .background(.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 24))
                VStack(alignment: .leading, spacing: 16) {
                    Text("Top Shelf").font(.system(size: 32, weight: .bold))
                    Text("What appears above the Home Screen when Beeb is in your top row.").font(.system(size: 22)).foregroundStyle(.secondary)
                    BeebNavigationSegments(title: "Top Shelf", options: TopShelfSource.allCases.map(\.rawValue), selection: $topShelfSource)
                        .frame(width: 1200).accessibilityIdentifier("TopShelfPicker")
                    Text("Mix shows Continue Watching, Saved and Live TV together. If the list you choose is empty, Live TV is shown instead.")
                        .font(.system(size: 22)).foregroundStyle(.secondary)
                }.padding(32).frame(maxWidth: .infinity, alignment: .leading)
                    .background(.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 24))
                    .focusSection()
                    .onChange(of: topShelfSource) { _, _ in TVTopShelfContentProvider.topShelfContentDidChange() }
                Toggle("Offer watch from start for live TV", isOn: $offerLiveFromStart)
                Text("When on, opening a channel part-way through a programme asks whether to watch from the start or live. When off, live TV always starts live. You can also jump back with Watch from start in the player.")
                    .font(.system(size: 22)).foregroundStyle(.secondary)
                Toggle("Autoplay next episode", isOn: $autoplayNextEpisode)
                Text("When on, the next episode starts 10 seconds after one finishes (press Cancel to stay). A Next episode button appears in the last 30 seconds either way.")
                    .font(.system(size: 22)).foregroundStyle(.secondary)
                Toggle("Remember place in each tab", isOn: $rememberTabPlace)
                Text("When on, Home, Search, Browse, Channels, 4K UHD and Saved each keep their scroll position and any page you opened, so switching tabs and back returns you to where you were. With the sidebar, press Left on an open page to switch tabs. Takes effect the next time Beeb starts: close it from the app switcher (press the TV button twice, swipe up on Beeb) or restart the Apple TV.")
                    .font(.system(size: 22)).foregroundStyle(.secondary)
                Toggle("Display 4K UHD category", isOn: $display4KUHDCategory)
                    .accessibilityIdentifier("Display4KUHDCategoryToggle").rememberSidebarFocus()
                Text("Playback automatically selects the best available quality, including 4K HDR when available. Live channel quality adapts to the stream BBC supplies.").foregroundStyle(.secondary)
                NavigationLink {
                    FavouriteChannelsView(channels: LiveShelfChannel.defaults)
                } label: {
                    RegionSettingLabel(title: "Favourite channels", value: favourites.ids.isEmpty ? "None" : "\(favourites.ids.count) chosen")
                }.rememberSidebarFocus()
                NavigationLink {
                    RegionSelectionView(title: "BBC One region", choices: RegionalChannels.bbcOne, selection: $bbcOne)
                } label: { RegionSettingLabel(title: "BBC One region", value: RegionalChannels.bbcOne.first { $0.id == bbcOne }?.title ?? "London") }.rememberSidebarFocus()
                NavigationLink {
                    RegionSelectionView(title: "BBC Two version", choices: RegionalChannels.bbcTwo, selection: $bbcTwo)
                } label: { RegionSettingLabel(title: "BBC Two version", value: RegionalChannels.bbcTwo.first { $0.id == bbcTwo }?.title ?? "England / Scotland") }.rememberSidebarFocus()
                Button("Refresh homepage") { Task { await catalogue.refreshHome(force: true) } }.disabled(catalogue.loading).rememberSidebarFocus()
                Text("Programme listings load only when you select a category or letter. Series and episodes load when you open a programme. Saved programmes include all their series.")
                if let warning = catalogue.storageWarning { Text(warning).foregroundStyle(.orange) }
                UHDSetupView()
                Text("Beeb \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "") • Independent BBC player").font(.caption).foregroundStyle(.secondary)
            }.font(.system(size: 26)).padding(60)
        }
    }
}

private struct RegionSettingLabel: View {
    let title: String
    let value: String
    var body: some View {
        HStack { Text(title); Spacer(); Text(value).foregroundStyle(.secondary); Image(systemName: "chevron.right") }
            .frame(maxWidth: .infinity).padding(.vertical, 0)
    }
}
private struct RegionSelectionView: View {
    let title: String
    let choices: [RegionalChannelChoice]
    @Binding var selection: String
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            Text(title).font(.system(size: 52, weight: .bold))
            ScrollView {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 36), GridItem(.flexible())], spacing: 22) {
                    ForEach(choices) { choice in
                        Button {
                            selection = choice.id
                            dismiss()
                        } label: {
                            HStack {
                                Text(choice.title); Spacer()
                                Image(systemName: selection == choice.id ? "checkmark.circle.fill" : "circle").opacity(selection == choice.id ? 1 : 0.3).symbolRenderingMode(.palette).foregroundStyle(selection == choice.id ? Color.pink : Color.secondary)
                            }.frame(maxWidth: .infinity).padding(.horizontal, 16).padding(.vertical, 14)
                        }.buttonStyle(OutlinedActionButtonStyle())
                    }
                }.padding(.horizontal, 36).padding(.vertical, 20)
            }.scrollClipDisabled()
        }.padding(60)
        .beebPageBackground()
        .onExitCommand { dismiss() }
    }
}

/// Settings › Remember place in each tab.
enum TabPlace { static let settingKey = "rememberTabPlace" }
/// One sidebar focus memory per kept tab.
@MainActor private final class TabFocusMemories: ObservableObject {
    private var memories: [BeebTab: NavigationFocusMemory] = [:]
    func memory(for tab: BeebTab) -> NavigationFocusMemory {
        if let memory = memories[tab] { return memory }
        let memory = NavigationFocusMemory()
        memories[tab] = memory
        return memory
    }
    func reset(keeping tab: BeebTab?) { memories = memories.filter { $0.key == tab } }
}
/// Reports when a tab's root view is on screen: it disappears while a page is pushed over it. Each instance has its own
/// id, so a rebuilt root appearing before the old one disappears is still counted correctly.
private struct RootVisibility: ViewModifier {
    let report: (UUID, Bool) -> Void
    @State private var id = UUID()
    func body(content: Content) -> some View {
        content.onAppear { report(id, true) }.onDisappear { report(id, false) }
    }
}
private struct RootBackAction: ViewModifier {
    let active: Bool
    let action: () -> Void
    @ViewBuilder func body(content: Content) -> some View {
        if active { content.onExitCommand(perform: action) } else { content }
    }
}

struct ProfilePillStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { ProfilePillSurface(content: configuration.label, pressed: configuration.isPressed) }
}
private struct ProfilePillSurface<Content: View>: View {
    let content: Content
    let pressed: Bool
    @Environment(\.isFocused) private var focused
    var body: some View {
        content.font(.system(size: 22, weight: .semibold))
            .foregroundStyle(focused ? Color.black : Color.white.opacity(0.9))
            .padding(.horizontal, 20).padding(.vertical, 16)
            .background { Capsule().fill(focused ? Color.white : Color.white.opacity(0.08)) }
            .shadow(color: .pink.opacity(focused ? 0.55 : 0), radius: 20)
            .scaleEffect(pressed ? 0.96 : focused ? 1.06 : 1)
            .animation(.easeOut(duration: 0.15), value: focused)
            .focusEffectDisabled()
    }
}
/// "Who's watching?" grid for any number of profiles. Back keeps the current profile unless a choice is required.
struct WhoIsWatchingView: View {
    @ObservedObject private var store = ProfileStore.shared
    let required: Bool
    let dismiss: () -> Void
    let choose: (String) -> Void
    @FocusState private var focused: String?
    @State private var pending: String?
    var body: some View {
        VStack(spacing: 60) {
            Text("Who's watching?").font(.system(size: 56, weight: .bold))
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 260, maximum: 300), spacing: 40)], spacing: 40) {
                ForEach(store.profiles) { profile in
                    Button { if store.needsPIN(toSelect: profile.id) { pending = profile.id } else { choose(profile.id) } } label: {
                        ProfileAvatar(name: profile.name, current: profile.id == store.current)
                    }.buttonStyle(ProgrammeCardStyle()).focused($focused, equals: profile.id)
                }
            }.frame(maxWidth: 1400)
            if !required { Text("Press Back to keep \(store.currentProfile.name)").font(.system(size: 22)).foregroundStyle(.secondary) }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
        .beebPageBackground()
        .defaultFocus($focused, store.current)
        .onExitCommand { if !required { dismiss() } }
        .interactiveDismissDisabled(required)
        .fullScreenCover(item: Binding(get: { pending.map { PendingProfile(id: $0) } }, set: { pending = $0?.id })) { item in
            PINPadView(title: "Enter the kids PIN to switch to \(store.name(item.id))", validate: { $0 == store.kidsPIN }) { pin in
                let id = item.id
                pending = nil
                if pin != nil { choose(id) }
            }
        }
    }
}

/// Round initial avatar used in the picker and Settings.
struct ProfileAvatar: View {
    let name: String
    let current: Bool
    var size: CGFloat = 200
    var body: some View {
        VStack(spacing: size * 0.09) {
            Text(String(name.prefix(1)).uppercased()).font(.system(size: size * 0.4, weight: .bold))
                .frame(width: size, height: size).background(Circle().fill(Color.pink.opacity(0.85)))
                .overlay { if current { Circle().strokeBorder(.white, lineWidth: max(4, size * 0.03)) } }
            Text(name.isEmpty ? " " : name).font(.system(size: max(22, size * 0.16), weight: .semibold)).lineLimit(1)
        }.padding(size * 0.12)
    }
}
/// Add or edit a profile: a real text field (opens the Apple TV keyboard), Save / Switch to / Remove / Cancel.
struct ProfileEditView: View {
    @ObservedObject private var store = ProfileStore.shared
    let profileID: String?
    let done: () -> Void
    @State private var name = ""
    @State private var confirmRemove = false
    @State private var kids = false
    @FocusState private var nameFocused: Bool
    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    var body: some View {
        VStack(alignment: .leading, spacing: 44) {
            Text(profileID == nil ? "Add profile" : "Edit profile").font(.system(size: 56, weight: .bold))
            HStack(spacing: 48) {
                ProfileAvatar(name: trimmed.isEmpty ? "?" : trimmed, current: profileID == store.current, size: 180)
                VStack(alignment: .leading, spacing: 12) {
                    Text("Name").font(.system(size: 24, weight: .semibold)).foregroundStyle(.secondary)
                    TextField("Name", text: $name).font(.system(size: 32)).frame(width: 760).focused($nameFocused)
                        .textInputAutocapitalization(.words).autocorrectionDisabled()
                    Toggle("Kids profile", isOn: $kids).frame(width: 760).padding(.top, 12)
                    Text("CBeebies and CBBC only, no programmes with BBC guidance warnings, and no Settings.")
                        .font(.system(size: 20)).foregroundStyle(.secondary).frame(width: 760, alignment: .leading)
                }
            }
            HStack(spacing: 24) {
                Button(profileID == nil ? "Add profile" : "Save") {
                    if let id = profileID { store.rename(id, to: trimmed); store.setKids(id, kids) }
                    else if let added = store.add(trimmed) { store.setKids(added.id, kids) }
                    done()
                }.buttonStyle(PrimaryPlayButtonStyle()).disabled(trimmed.isEmpty)
                if let id = profileID, id != store.current {
                    Button("Switch to") { store.rename(id, to: trimmed); store.select(id); done() }
                }
                if let id = profileID, store.profiles.count > 1, store.profiles.contains(where: { $0.id == id }) {
                    Button("Remove") { confirmRemove = true }
                }
                Button("Cancel") { done() }
            }.buttonStyle(OutlinedActionButtonStyle())
        }.padding(90).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .beebPageBackground()
        .onAppear {
            if let id = profileID { name = store.name(id); kids = store.profiles.first { $0.id == id }?.kids ?? false } else { nameFocused = true }
        }
        .onExitCommand { done() }
        .alert("Remove \(store.name(profileID ?? ""))?", isPresented: $confirmRemove) {
            Button("Remove", role: .destructive) { if let id = profileID { store.remove(id) }; done() }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Their Continue Watching and Saved list will be deleted on every Apple TV.") }
    }
}

// typographic channel wordmark, in the style of the official app's channel strip.
struct ChannelWordmark: View {
    let id: String
    let title: String
    private var style: (label: String, colour: Color) { Self.style(id: id, title: title) }
    static func style(id: String, title: String) -> (label: String, colour: Color) {
        switch true {
        case id.hasPrefix("bbc_one"): return ("ONE", Color(red: 0.89, green: 0.28, blue: 0.27))
        case id.hasPrefix("bbc_two"): return ("TWO", Color(red: 0.42, green: 0.23, blue: 0.62))
        case id.hasPrefix("bbc_three"): return ("THREE", Color(red: 0.55, green: 0.75, blue: 0.13))
        case id.hasPrefix("bbc_four"): return ("FOUR", Color(red: 0.12, green: 0.36, blue: 0.62))
        case id == "cbbc": return ("CBBC", Color(red: 0.36, green: 0.73, blue: 0.24))
        case id == "cbeebies": return ("CBeebies", Color(red: 0.98, green: 0.76, blue: 0.10))
        case id.hasPrefix("bbc_news"): return ("NEWS", Color(red: 0.73, green: 0.10, blue: 0.10))
        case id.hasPrefix("bbc_parliament"): return ("PARLIAMENT", Color(red: 0.15, green: 0.42, blue: 0.33))
        case id.hasPrefix("bbc_scotland"): return ("SCOTLAND", Color(red: 0.10, green: 0.30, blue: 0.62))
        case id.hasPrefix("bbc_alba"): return ("ALBA", Color(red: 0.05, green: 0.55, blue: 0.62))
        case id.hasPrefix("s4c"): return ("S4C", Color(red: 0.95, green: 0.55, blue: 0.10))
        default: return (title.replacingOccurrences(of: "BBC ", with: "").uppercased(), Color(white: 0.2))
        }
    }
    var body: some View {
        Text(style.label).font(.system(size: 24, weight: .heavy)).tracking(0.5)
            .foregroundStyle(id == "cbeebies" ? Color.black : Color.white)
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(style.colour, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .shadow(color: .black.opacity(0.4), radius: 6, y: 2)
            .accessibilityLabel(title)
    }
}
/// Thin line along the bottom of a live tile: how far through the current programme we are.
struct LiveProgressLine: View {
    let programme: LiveProgramme?
    var body: some View {
        if let p = programme, let start = p.start, p.end > start {
            let fraction = min(1, max(0, Date().timeIntervalSince(start) / p.end.timeIntervalSince(start)))
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Rectangle().fill(.black.opacity(0.45))
                    Rectangle().fill(Color.pink).frame(width: g.size.width * fraction)
                }
            }.frame(height: 6).clipShape(UnevenRoundedRectangle(bottomLeadingRadius: 10, bottomTrailingRadius: 10))
        }
    }
}

private struct PendingProfile: Identifiable { let id: String }

/// Remote-friendly 4-digit PIN pad. validate == nil: choose a new PIN; otherwise check it. Back cancels.
struct PINPadView: View {
    let title: String
    let validate: ((String) -> Bool)?
    let done: (String?) -> Void
    @State private var digits = ""
    @State private var message = ""
    private let keys = ["1", "2", "3", "4", "5", "6", "7", "8", "9", "Delete", "0", "Cancel"]
    var body: some View {
        VStack(spacing: 36) {
            Text(title).font(.system(size: 40, weight: .bold)).multilineTextAlignment(.center)
            HStack(spacing: 24) {
                ForEach(0..<4, id: \.self) { i in
                    Circle().fill(i < digits.count ? Color.white : Color.white.opacity(0.2)).frame(width: 30, height: 30)
                }
            }
            Text(message.isEmpty ? " " : message).font(.system(size: 24)).foregroundStyle(.orange)
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(180), spacing: 24), count: 3), spacing: 24) {
                ForEach(keys, id: \.self) { key in
                    Button(key) { press(key) }.buttonStyle(OutlinedActionButtonStyle()).frame(width: 180)
                }
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
        .beebPageBackground()
        .onExitCommand { done(nil) }
    }
    private func press(_ key: String) {
        switch key {
        case "Cancel": done(nil)
        case "Delete": if !digits.isEmpty { digits.removeLast() }
        default:
            guard digits.count < 4 else { return }
            digits += key; message = ""
            if digits.count == 4 {
                if let validate, !validate(digits) { message = "That PIN isn't right."; digits = "" }
                else { done(digits) }
            }
        }
    }
}

/// Home for a kids profile: their Continue Watching plus CBeebies and CBBC programmes.
struct KidsHomeView: View {
    @ObservedObject var catalogue: CatalogueStore
    @ObservedObject var library: Library
    private struct Row: Identifiable { let id: String; let title: String; let shows: [CatalogueShow] }
    private struct EpisodeRow: Identifiable { let id: String; let title: String; let episodes: [CatalogueEpisode] }
    @State private var rows: [Row] = []
    @State private var highlights: [EpisodeRow] = []
    @State private var detail: Programme?
    @State private var error: String?
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 36) {
                ContinueWatchingRow(catalogue: catalogue, library: library)
                if rows.isEmpty && highlights.isEmpty && error == nil { ProgressView("Getting CBeebies and CBBC…") }
                if let error { Text(error).foregroundStyle(.orange) }
                // The channels' own featured rows first (what the BBC is promoting today), then A-Z programmes.
                ForEach(highlights) { row in
                    VStack(alignment: .leading, spacing: 12) {
                        Text(row.title).font(.system(size: 36, weight: .bold))
                        ScrollView(.horizontal) {
                            LazyHStack(alignment: .top, spacing: 36) {
                                ForEach(row.episodes) { episode in
                                    Button { detail = episode.programme } label: { GuideCard(programme: episode.programme, width: CardMetrics.row) }
                                        .buttonStyle(ProgrammeCardStyle())
                                }
                            }.padding(.vertical, 24).padding(.horizontal, 8)
                        }.scrollClipDisabled()
                    }.focusSection()
                }
                ForEach(rows) { row in
                    VStack(alignment: .leading, spacing: 12) {
                        Text(row.title).font(.system(size: 36, weight: .bold))
                        ScrollView(.horizontal) {
                            LazyHStack(spacing: 36) {
                                ForEach(row.shows) { show in
                                    NavigationLink { CatalogueShowView(show: show, catalogue: catalogue, library: library) } label: {
                                        ShowCard(show: show).frame(width: CardMetrics.row)
                                    }.buttonStyle(ProgrammeCardStyle()).programmeMenu(show, library: library)
                                }
                            }.padding(.vertical, 24).padding(.horizontal, 8)
                        }.scrollClipDisabled()
                    }.focusSection()
                }
            }.padding(60)
        }
        .sheet(item: $detail) { DetailView(programme: $0, library: library) }
        .task {
            // Featured rows from both channels (episodes with guidance are never shown on a kids profile).
            async let cbeebies = ChannelGuideAPI.load("cbeebies")
            async let cbbc = ChannelGuideAPI.load("cbbc")
            var featured: [EpisodeRow] = []
            for (name, guide) in [("CBeebies", await cbeebies), ("CBBC", await cbbc)] {
                let clean = { (list: [CatalogueEpisode]) in list.filter { ($0.programme.guidance ?? "").isEmpty } }
                let top = clean(guide.featured)
                if !top.isEmpty { featured.append(EpisodeRow(id: name + "-featured", title: "Featured on \(name)", episodes: top)) }
                for row in guide.rows {
                    let episodes = clean(row.episodes)
                    if !episodes.isEmpty { featured.append(EpisodeRow(id: name + "-" + row.id, title: "\(name): \(row.title)", episodes: episodes)) }
                }
            }
            highlights = featured
            var loaded: [Row] = []
            for (id, title) in [("cbeebies", "CBeebies A–Z"), ("cbbc", "CBBC A–Z")] {
                if let page = try? await DiscoveryAPI().page(category: id, page: 1), !page.shows.isEmpty {
                    loaded.append(Row(id: id, title: title, shows: page.shows))
                }
            }
            rows = loaded
            if loaded.isEmpty && featured.isEmpty { error = "CBeebies and CBBC programmes couldn't be loaded. Try again later." }
        }
    }
}

// data + views
struct ChannelFeatured {
    struct Row: Identifiable { let id: String; let title: String; let episodes: [CatalogueEpisode] }
    var featured: [CatalogueEpisode] = []
    var rows: [Row] = []
    var loadedAt = Date()
    /// Highlights change through the day: reload when older than 30 minutes.
    var stale: Bool { Date().timeIntervalSince(loadedAt) > 1800 }
}
enum ChannelGuideAPI {
    static func load(_ channelID: String) async -> ChannelFeatured {
        guard channelID.range(of: "^[a-z0-9_]+$", options: .regularExpression) != nil else { return ChannelFeatured() }
        let api = DiscoveryAPI()
        func json(_ path: String) async -> [String: Any]? {
            guard let url = URL(string: "https://ibl.api.bbc.co.uk/ibl/v1/" + path), let data = try? await api.fetch(url) else { return nil }
            return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        }
        var guide = ChannelFeatured()
        guard let elements = ((await json("channels/\(channelID)/highlights"))?["channel_highlights"] as? [String: Any])?["elements"] as? [[String: Any]] else { return guide }
        var groups: [(String, String)] = []
        for element in elements {
            let type = element["type"] as? String ?? ""
            if type == "episode", let episode = try? CatalogueAPI.episode(element) { guide.featured.append(episode) }
            else if type.hasPrefix("group"), let id = element["id"] as? String, let title = element["title"] as? String,
                    id.range(of: "^[a-z0-9]+$", options: .regularExpression) != nil { groups.append((id, title)) }
        }
        // The groups are independent: fetch them together and keep BBC's order.
        let rows = await withTaskGroup(of: (Int, ChannelFeatured.Row?).self) { tasks in
            for (index, group) in groups.prefix(8).enumerated() {
                tasks.addTask {
                    let items = ((await json("groups/\(group.0)/episodes?per_page=24"))?["group_episodes"] as? [String: Any])?["elements"] as? [[String: Any]] ?? []
                    let episodes = items.compactMap { try? CatalogueAPI.episode($0) }
                    return (index, episodes.isEmpty ? nil : ChannelFeatured.Row(id: group.0, title: group.1, episodes: episodes))
                }
            }
            var found = [(Int, ChannelFeatured.Row?)]()
            for await value in tasks { found.append(value) }
            return found.sorted { $0.0 < $1.0 }.compactMap(\.1)
        }
        guide.rows = rows
        guide.loadedAt = Date()
        return guide
    }
}
/// Big wordmark in the channel strip: brand colour when focused, underline when it's the channel shown below.
struct ChannelStripStyle: ButtonStyle {
    let id: String
    let title: String
    let selected: Bool
    func makeBody(configuration: Configuration) -> some View {
        ChannelStripSurface(content: configuration.label, colour: ChannelWordmark.style(id: id, title: title).colour,
                            selected: selected, pressed: configuration.isPressed)
    }
}
private struct ChannelStripSurface<Content: View>: View {
    let content: Content
    let colour: Color
    let selected: Bool
    let pressed: Bool
    @Environment(\.isFocused) private var focused
    var body: some View {
        content.font(.system(size: 30, weight: .heavy)).lineLimit(1).fixedSize()
            .foregroundStyle(Color.white.opacity(focused || selected ? 1 : 0.7))
            .padding(.horizontal, 22).frame(minWidth: 110, minHeight: 70)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(focused ? colour : Color.clear))
            .overlay(alignment: .bottom) { if selected && !focused { Capsule().fill(colour).frame(height: 5).padding(.horizontal, 18).offset(y: -4) } }
            .scaleEffect(pressed ? 0.96 : focused ? 1.06 : 1)
            .shadow(color: .black.opacity(focused ? 0.45 : 0), radius: 10, y: 4)
            .animation(.easeOut(duration: 0.15), value: focused)
            .focusEffectDisabled()
    }
}
/// First card in the row: what's on now, with an ON NOW badge and progress line.
struct OnNowCard: View {
    let channel: LiveChannel
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ProgrammeThumbnail(url: channel.current?.image, uhd: false)
                .overlay(alignment: .topLeading) {
                    CardBadge(text: "ON NOW", systemImage: "dot.radiowaves.left.and.right", foreground: Color(red: 0.2, green: 0.85, blue: 0.75)).padding(10)
                }
                .overlay(alignment: .bottom) { LiveProgressLine(programme: channel.current) }
                .shadow(color: .black.opacity(0.35), radius: 8, y: 4)
            Text(channel.current?.title ?? channel.title).cardTitle().lineLimit(1).padding(.top, 8)
            Text(channel.current.map { "Live until " + $0.end.formatted(date: .omitted, time: .shortened) } ?? "Watch live")
                .cardDetail().foregroundStyle(.secondary).lineLimit(1)
            if let next = channel.next, let start = next.start {
                Text("Next: \(next.title) at \(start.formatted(date: .omitted, time: .shortened))")
                    .cardDetail().foregroundStyle(.secondary).lineLimit(1)
            }
        }.padding(14).frame(width: CardMetrics.hero, alignment: .leading)
    }
}
/// Programme card in the guide rows: the programme's name (as the official app does), subtitle underneath.
struct GuideCard: View {
    let programme: Programme
    let width: CGFloat
    @Environment(\.isFocused) private var focused
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ProgrammeThumbnail(url: programme.image, uhd: programme.uhdListed == true, hdr: programme.hdrListed == true)
                .shadow(color: .black.opacity(0.35), radius: 8, y: 4)
            Text(programme.showTitle ?? programme.title).cardTitle().lineLimit(1)
                .foregroundStyle(focused ? Color.white : Color.white.opacity(0.8)).padding(.top, 8)
            Text(programme.episodeSubtitle ?? " ").cardDetail().foregroundStyle(.secondary).lineLimit(1)
        }.padding(14).frame(width: width, alignment: .leading)
    }
}

/// Settings › Favourite channels: pick favourites, then order them. Favourites lead the channel strip, the guide
/// and the Top Shelf. Select a favourite to pick it up, move it with Up and Down, and select again to drop it.
struct FavouriteChannelsView: View {
    let channels: [LiveShelfChannel]
    @ObservedObject private var favourites = FavouriteChannels.shared
    @State private var moving: String?
    @FocusState private var focused: String?
    private func title(_ id: String) -> String { channels.first { FavouriteChannels.canonical($0.id) == id }?.title ?? id }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                Text("Favourite channels").font(.system(size: 52, weight: .bold))
                Text("Favourites come first in the channel strip, the guide and the Top Shelf. Each profile has its own, and they sync with household sync. You can also long-press a channel in the strip.")
                    .font(.system(size: 24)).foregroundStyle(.secondary)
                if !favourites.ids.isEmpty {
                    Text(moving == nil ? "Your order: select a channel to move it" : "Moving: use Up and Down, then select to drop")
                        .font(.system(size: 30, weight: .semibold)).padding(.top, 10)
                    ForEach(Array(favourites.ids.enumerated()), id: \.element) { index, id in
                        HStack(spacing: 18) {
                            Button {
                                moving = moving == id ? nil : id
                            } label: {
                                HStack(spacing: 18) {
                                    Text("\(index + 1)").monospacedDigit().foregroundStyle(.secondary).frame(width: 44, alignment: .trailing)
                                    Text(title(id)); Spacer()
                                    Image(systemName: moving == id ? "arrow.up.arrow.down.circle.fill" : "line.3.horizontal")
                                }.frame(maxWidth: .infinity)
                            }.buttonStyle(OutlinedActionButtonStyle()).focused($focused, equals: id)
                                .disabled(moving != nil && moving != id)
                                .accessibilityHint(moving == id ? "Use Up and Down to move, then select" : "Select to move")
                            Button { favourites.remove(id) } label: { Image(systemName: "star.slash") }
                                .buttonStyle(OutlinedActionButtonStyle(square: true)).disabled(moving != nil)
                                .accessibilityLabel("Remove \(title(id)) from favourites")
                        }
                    }
                    .onMoveCommand { direction in
                        guard let id = moving, direction == .up || direction == .down else { return }
                        favourites.move(id, by: direction == .up ? -1 : 1)
                        focused = id
                    }
                }
                Text("All channels").font(.system(size: 30, weight: .semibold)).padding(.top, 10)
                ForEach(channels, id: \.id) { channel in
                    let on = favourites.contains(channel.id)
                    Button { favourites.toggle(channel.id) } label: {
                        HStack { Text(channel.title); Spacer(); Image(systemName: on ? "star.fill" : "star").foregroundStyle(on ? Color.yellow : Color.secondary) }
                            .frame(maxWidth: .infinity)
                    }.buttonStyle(OutlinedActionButtonStyle()).disabled(moving != nil)
                        .accessibilityValue(on ? "Favourite" : "")
                }
            }.padding(.horizontal, 36).padding(.vertical, 20)
        }.scrollClipDisabled().padding(60)
        .beebPageBackground()
        .onExitCommand(perform: moving == nil ? nil : { moving = nil })
    }
}
