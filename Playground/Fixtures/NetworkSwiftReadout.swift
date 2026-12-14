import MachO
import Network
import UIKit

private func hasInterfaceMarker(_ text: String) -> Bool {
    text.contains(", interface: ") || text.contains(", fallback: ")
}

@inline(never)
private func witnessHasInterfaceMarker<Value: CustomDebugStringConvertible>(_ value: Value) -> Bool {
    hasInterfaceMarker(value.debugDescription)
}

private final class PathDescriptionController: UIViewController {
    private let monitor = NWPathMonitor()
    private let live = UILabel()
    private let saved = UILabel()
    private let savedHeading = UILabel()
    private let readButton = UIButton(type: .system)
    private var savedPath: NWPath?
    private var savedReads = 0

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        let title = UILabel()
        configure(title, "Swift path descriptions", .title2)
        let liveHeading = UILabel()
        configure(liveHeading, "Live path", .headline)
        configure(live, "Waiting for a path", .body)
        configure(savedHeading, "Saved path", .headline)
        configure(saved, "Waiting for a connected path", .body)
        live.accessibilityIdentifier = "livePath"
        saved.accessibilityIdentifier = "savedPath"

        readButton.setTitle("Read saved", for: .normal)
        readButton.titleLabel?.font = .preferredFont(forTextStyle: .body)
        readButton.titleLabel?.adjustsFontForContentSizeCategory = true
        readButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        readButton.isEnabled = false
        readButton.addTarget(self, action: #selector(readSaved), for: .touchUpInside)

        let content = UIStackView(arrangedSubviews: [title, liveHeading, live, savedHeading, saved, readButton])
        content.axis = .vertical
        content.spacing = 8
        content.setCustomSpacing(20, after: live)
        content.translatesAutoresizingMaskIntoConstraints = false
        let scroll = UIScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scroll)
        scroll.addSubview(content)
        let safe = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: safe.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: safe.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: safe.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: safe.bottomAnchor),
            content.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 20),
            content.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -20),
            content.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 20),
            content.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -20),
            content.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor, constant: -40)
        ])

        monitor.pathUpdateHandler = { [weak self] path in
            guard let self = self else { return }
            self.live.text = Self.describe(path)
            if self.savedPath == nil && path.status == .satisfied {
                self.savedPath = path
                self.readButton.isEnabled = true
                self.readSaved()
            }
        }
        monitor.start(queue: .main)
    }

    deinit { monitor.cancel() }

    private func configure(_ label: UILabel, _ text: String, _ style: UIFont.TextStyle) {
        label.text = text
        label.font = .preferredFont(forTextStyle: style)
        label.adjustsFontForContentSizeCategory = true
        label.numberOfLines = 0
    }

    @objc private func readSaved() {
        guard let path = savedPath else { return }
        savedReads += 1
        savedHeading.text = "Saved path (read \(savedReads))"
        saved.text = Self.describe(path)
    }

    private static func describe(_ path: NWPath) -> String {
        let status: String
        switch path.status {
        case .satisfied: status = "Connected"
        case .unsatisfied: status = "Not connected"
        case .requiresConnection: status = "Connection required"
        @unknown default: status = "Unknown"
        }
        return autoreleasepool {
            let direct = hasInterfaceMarker(path.debugDescription) ? "Yes" : "No"
            let reflection = hasInterfaceMarker(String(reflecting: path)) ? "Yes" : "No"
            let witness = witnessHasInterfaceMarker(path) ? "Yes" : "No"
            let wifi = path.usesInterfaceType(.wifi) ? "Yes" : "No"
            var loaderSeen = false
            var sensorsSeen = false
            for index in 0..<_dyld_image_count() {
                guard let image = _dyld_get_image_name(index) else { continue }
                switch (String(cString: image) as NSString).lastPathComponent {
                case "Reverie.dylib": loaderSeen = true
                case "ReverieSensors.dylib": sensorsSeen = true
                default: break
                }
            }
            return """
            PID: \(ProcessInfo.processInfo.processIdentifier)
            Reverie.dylib loaded: \(loaderSeen ? "Yes" : "No")
            ReverieSensors.dylib loaded: \(sensorsSeen ? "Yes" : "No")
            Status: \(status)
            Available interfaces: \(path.availableInterfaces.count)
            Uses Wi-Fi: \(wifi)
            Interface in debug description: \(direct)
            Interface in reflection: \(reflection)
            Interface through protocol: \(witness)
            """
        }
    }
}

@objc(ReverieSwiftPathDescriptionAppDelegate)
private final class CheckAppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = PathDescriptionController()
        self.window = window
        window.makeKeyAndVisible()
        return true
    }
}

UIApplicationMain(CommandLine.argc, CommandLine.unsafeArgv, nil, NSStringFromClass(CheckAppDelegate.self))
