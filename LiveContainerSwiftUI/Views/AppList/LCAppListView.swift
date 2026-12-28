import Combine
import SwiftUI
import UIKit

// The tab bar and the optional Apps sheet both host the same UIKit navigation stack.
struct LCAppListView: UIViewControllerRepresentable {
    @EnvironmentObject private var sharedModel: SharedModel
    @EnvironmentObject private var sceneDelegate: SceneDelegate
    @EnvironmentObject private var downloadHelper: DownloadHelper
    @AppStorage("LCIconColumns", store: LCUtils.appGroupUserDefault) private var columns = LCAppGridLayout.defaultColumns
    @AppStorage("darkModeIcon", store: LCUtils.appGroupUserDefault) private var darkIcon = false
    @AppStorage("LCStrictHiding", store: LCUtils.appGroupUserDefault) private var strictHiding = false
    @AppStorage("LCAppStorageFilter", store: LCUtils.appGroupUserDefault) private var storageFilter: LCAppStorageFilter = .all
    @AppStorage("LCAppFilterNeedsJIT", store: LCUtils.appGroupUserDefault) private var filterNeedsJIT = false

    func makeUIViewController(context: Context) -> UINavigationController {
        let home = LCAppListViewController(sharedModel: sharedModel, sceneDelegate: sceneDelegate, downloadHelper: downloadHelper) { storage, needsJIT in
            storageFilter = storage
            filterNeedsJIT = needsJIT
        }
        return UINavigationController(rootViewController: home)
    }

    func updateUIViewController(_ navigation: UINavigationController, context: Context) {
        guard let home = navigation.viewControllers.first as? LCAppListViewController else { return }
        home.update(columns: columns, darkIcon: darkIcon, strictHiding: strictHiding,
                    storageFilter: storageFilter, filterNeedsJIT: filterNeedsJIT)
    }
}

extension LCAppGridLayout {
    static let defaultColumns = SharedModel.isPhone ? 4 : 6
}

final class LCAppListViewController: UIViewController, LCAppModelDelegate, UISearchResultsUpdating {
    let sharedModel: SharedModel
    let sceneDelegate: SceneDelegate
    let downloadHelper: DownloadHelper
    private let grid = LCAppGrid()
    private let search = UISearchController(searchResultsController: nil)
    let installProgress = UIProgressView(progressViewStyle: .bar)
    var installObserver: NSKeyValueObservation?
    var installing = false {
        didSet {
            installProgress.isHidden = !installing
            if !installing {
                installObserver = nil
                installProgress.progress = 0
            }
            updateToolbar()
        }
    }
    var exportTemporaryDirectory: URL?
    weak var webController: UIViewController?

    private var columns = LCAppGridLayout.defaultColumns
    private var darkIcon = false
    private var strictHiding = false
    private var lastApps: [LCAppModel] = []
    private var lastHiddenApps: [LCAppModel] = []
    private var unlocked = false
    private var filter = LCAppListFilter()
    private var filterObservation: AnyCancellable?
    private let setFilters: (LCAppStorageFilter, Bool) -> Void
    private var modelsChanged: Bool {
        sharedModel.apps != lastApps || sharedModel.hiddenApps != lastHiddenApps || sharedModel.isHiddenAppUnlocked != unlocked
    }

    // Dragging persists the entire section. A filtered subset cannot replace the saved order.
    var canEditLayout: Bool { sharedModel.canEditAppGrid && !filter.isActive }

    init(sharedModel: SharedModel, sceneDelegate: SceneDelegate, downloadHelper: DownloadHelper,
         setFilters: @escaping (LCAppStorageFilter, Bool) -> Void) {
        self.sharedModel = sharedModel
        self.sceneDelegate = sceneDelegate
        self.downloadHelper = downloadHelper
        self.setFilters = setFilters
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if let exportTemporaryDirectory {
            try? FileManager.default.removeItem(at: exportTemporaryDirectory)
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "lc.appList.myApps".loc
        navigationController?.navigationBar.prefersLargeTitles = true
        navigationItem.largeTitleDisplayMode = .always
        search.searchResultsUpdater = self
        search.obscuresBackgroundDuringPresentation = false
        definesPresentationContext = true
        if #available(iOS 16.0, *) {
            navigationItem.preferredSearchBarPlacement = .stacked
        }
        navigationItem.hidesSearchBarWhenScrolling = true

        if !sharedModel.canEditAppGrid {
            NotificationCenter.default.addObserver(self, selector: #selector(refreshSharedLayout),
                                                   name: UIScene.didActivateNotification, object: nil)
        }
        grid.controller = self
        let collection = grid.collection
        // Search animates the top inset while the keyboard resizes the host.
        // Keep the grid's top edge fixed even if its height and position animate out of sync.
        collection.layer.anchorPoint = CGPoint(x: 0.5, y: 0)
        collection.frame = view.bounds
        collection.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(collection)
        setContentScrollView(collection, for: .top)
        installProgress.isHidden = !installing
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        // Settings may have changed an icon, lock state or the selected container.
        refresh()
    }

    @objc private func refreshSharedLayout(_ notification: Notification) {
        guard let scene = view.window?.windowScene, notification.object as? UIScene === scene else { return }
        refresh()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // Attach after the initial scroll position is set so search starts collapsed.
        if navigationItem.searchController == nil {
            navigationItem.searchController = search
        }
        navigationController?.navigationBar.attachProgressView(installProgress)
        handleAppRequest()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        installProgress.removeFromSuperview()
        if isEditing { setEditing(false, animated: false) }
    }

    func update(columns: Int, darkIcon: Bool, strictHiding: Bool, storageFilter: LCAppStorageFilter, filterNeedsJIT: Bool) {
        let changed = self.columns != columns || self.darkIcon != darkIcon || self.strictHiding != strictHiding || modelsChanged
            || filter.storage != storageFilter || filter.needsJIT != filterNeedsJIT
        self.columns = columns
        self.darkIcon = darkIcon
        self.strictHiding = strictHiding
        filter.storage = storageFilter
        filter.needsJIT = filterNeedsJIT
        guard isViewLoaded else { return }
        if changed {
            let countChanged = sharedModel.apps.count != lastApps.count || sharedModel.hiddenApps.count != lastHiddenApps.count
            refresh(animateChanges: countChanged && unlocked == sharedModel.isHiddenAppUnlocked)
        }
        if sharedModel.appRequest != nil {
            DispatchQueue.main.async { [weak self] in self?.handleAppRequest() }
        }
    }

    private func refresh(animateChanges: Bool = false) {
        if isEditing && !canEditLayout { setEditing(false, animated: false) }
        if modelsChanged {
            lastApps = sharedModel.apps
            lastHiddenApps = sharedModel.hiddenApps
            unlocked = sharedModel.isHiddenAppUnlocked
            let models = lastApps + (unlocked ? lastHiddenApps : [])
            filterObservation = Publishers.MergeMany(models.map { app in
                Publishers.CombineLatest3(app.$uiIsShared, app.$uiIsJITNeeded, app.$uiIs32bit)
                    .removeDuplicates { $0 == $1 }
                    .dropFirst()
            })
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refresh() }
        }
        for model in lastApps + lastHiddenApps {
            model.delegate = self
        }

        func results(_ apps: [LCAppModel], hidden: Bool) -> [LCAppModel] {
            let order = sharedModel.gridOrder(hidden: hidden)
            let ordered = order.restore(apps, id: \.gridIdentifier)
            guard filter.isActive else { return ordered }
            return ordered.filter {
                filter.matches(name: $0.displayName, bundleIdentifier: $0.bundleIdentifier,
                               isShared: $0.uiIsShared, needsJIT: $0.uiIsJITNeeded, is32Bit: $0.uiIs32bit)
            }
        }

        let visible = results(lastApps, hidden: false)
        // Never let a search or the total count reveal a locked app.
        let showHidden = strictHiding ? unlocked : !lastHiddenApps.isEmpty
        let hidden = unlocked ? results(lastHiddenApps, hidden: true) : []
        let count = visible.count + hidden.count
        var footer: [String] = []
        if showHidden && lastHiddenApps.isEmpty {
            footer.append("lc.appList.hideAppTip".loc)
        }
        if count == 0 && filter.isActive {
            footer.append("lc.appList.filter.noMatches".loc)
        } else if count > 0 {
            footer.append("lc.appList.appCounter %lld".localizeWithFormat(count))
        } else {
            footer.append((sharedModel.multiLCStatus == 2 ? "lc.appList.convertToSharedToShowInLC2" : "lc.appList.installTip").loc)
        }
        if sharedModel.multiLCStatus == 2 {
            footer.append("lc.appList.manageInPrimaryTip".loc)
        }
        grid.display(visible, hidden: showHidden ? hidden : nil,
                     skeletonCount: showHidden && !unlocked ? lastHiddenApps.count : 0,
                     footer: footer.joined(separator: "\n\n"),
                     darkIcon: darkIcon, columns: columns, animateChanges: animateChanges)
        updateToolbar()
    }

    private func updateToolbar() {
        if isEditing {
            navigationItem.leftBarButtonItems = nil
            navigationItem.rightBarButtonItems = [UIBarButtonItem(systemItem: .done, primaryAction: UIAction { [weak self] _ in
                self?.setEditing(false, animated: true)
            })]
            return
        }
        var left = [UIBarButtonItem]()
        if sharedModel.multiLCStatus != 2 {
            if installing {
                let spinner = UIActivityIndicatorView(style: .medium)
                spinner.startAnimating()
                left.append(UIBarButtonItem(customView: spinner))
            } else {
                let menu = UIMenu(children: [
                    UIAction(title: "lc.appList.installFromIpa".loc, image: UIImage(systemName: "doc.badge.plus")) { [weak self] _ in
                        self?.chooseIPA()
                    },
                    UIAction(title: "lc.appList.installFromUrl".loc, image: UIImage(systemName: "link.badge.plus")) { [weak self] _ in
                        Task { await self?.startInstallFromUrl() }
                    }
                ])
                left.append(UIBarButtonItem(systemItem: .add, menu: menu))
            }
        }
        if UserDefaults.sideStoreExist() {
            left.append(makeSideStoreItem())
        } else {
            left.append(UIBarButtonItem(image: UIImage(systemName: "questionmark"), primaryAction: UIAction(title: "lc.helpView.title".loc) { [weak self] _ in
                self?.showHelp()
            }))
        }
        navigationItem.leftBarButtonItems = left
        let link = UIBarButtonItem(image: UIImage(systemName: "link"), primaryAction: UIAction(title: "lc.appList.openLink".loc) { [weak self] _ in
            Task { await self?.promptForLink() }
        })
        link.accessibilityLabel = "lc.appList.openLink".loc
        navigationItem.rightBarButtonItems = [makeFilterItem(), link]
    }

    private func makeFilterItem() -> UIBarButtonItem {
        let storageActions = LCAppStorageFilter.allCases.map { storage in
            UIAction(title: storage.titleKey.loc, state: storage == filter.storage ? .on : .off) { [weak self] _ in
                guard let self else { return }
                setFilters(storage, filter.needsJIT)
            }
        }
        var items: [UIMenuElement] = [
            UIMenu(title: "lc.appList.filter.storage".loc, options: .displayInline, children: storageActions),
            UIAction(title: "lc.appList.filter.needsJIT".loc, state: filter.needsJIT ? .on : .off) { [weak self] _ in
                guard let self else { return }
                setFilters(filter.storage, !filter.needsJIT)
            }
        ]
        if filter.hasFilters {
            items.append(UIAction(title: "lc.appList.filter.clear".loc) { [weak self] _ in self?.setFilters(.all, false) })
        }
        if sharedModel.canEditAppGrid {
            let edit = editLayoutAction()
            if !canEditLayout || (lastApps.isEmpty && (!unlocked || lastHiddenApps.isEmpty)) {
                edit.attributes = .disabled
            }
            items.append(edit)
        }
        let icon = filter.hasFilters ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle"
        let item = UIBarButtonItem(image: UIImage(systemName: icon), menu: UIMenu(children: items))
        item.accessibilityLabel = "lc.appList.filter.sortAndFilter".loc
        return item
    }

    private func makeSideStoreItem() -> UIBarButtonItem {
        let button = UIButton(type: .custom)
        button.accessibilityLabel = "SideStore"
        button.addAction(UIAction { [weak self] _ in
            LCUtils.openSideStore(delegate: self)
        }, for: .primaryActionTriggered)

        let icon = BuiltInSideStoreAppInfo.shared.iconIsDarkIcon(darkIcon)
        let imageView = UIImageView(image: icon?.withRenderingMode(.alwaysOriginal) ?? UIImage(systemName: "app"))
        let side = min(32, UIFont.preferredFont(forTextStyle: .body, compatibleWith: traitCollection).lineHeight.rounded())
        imageView.contentMode = .scaleAspectFit
        imageView.clipsToBounds = true
        imageView.layer.cornerCurve = .continuous
        imageView.layer.cornerRadius = side * 16 / 60
        imageView.translatesAutoresizingMaskIntoConstraints = false
        button.addSubview(imageView)
        let height = button.heightAnchor.constraint(equalToConstant: 44)
        height.priority = .defaultHigh
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: 44),
            height,
            imageView.centerXAnchor.constraint(equalTo: button.centerXAnchor),
            imageView.centerYAnchor.constraint(equalTo: button.centerYAnchor),
            imageView.widthAnchor.constraint(equalToConstant: side),
            imageView.heightAnchor.constraint(equalToConstant: side)
        ])
        return UIBarButtonItem(customView: button)
    }

    func editLayoutAction() -> UIAction {
        UIAction(title: "lc.appList.editLayout".loc, image: UIImage(systemName: "square.grid.2x2")) { [weak self] _ in
            self?.setEditing(true, animated: true)
        }
    }

    override func setEditing(_ editing: Bool, animated: Bool) {
        guard editing != isEditing, !editing || canEditLayout else { return }
        super.setEditing(editing, animated: animated)
        if editing {
            view.endEditing(true)
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        }
        search.searchBar.isUserInteractionEnabled = !editing
        grid.setEditingLayout(editing)
        updateToolbar()
    }

    func unlockHiddenApps() {
        guard !isEditing, !sharedModel.isHiddenAppUnlocked else { return }
        Task {
            do {
                // The shared model publishes a successful unlock to the grid.
                _ = try await LCUtils.authenticateUser()
            } catch {
                showError(error.localizedDescription)
            }
        }
    }

    func updateSearchResults(for searchController: UISearchController) {
        let text = (searchController.searchBar.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard filter.query != text else { return }
        filter.query = text
        refresh()
    }

    func closeNavigationView() {
        navigationController?.popToRootViewController(animated: true)
    }
}
