import UIKit
import WebKit
import Network

@main
class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        let w = UIWindow(frame: UIScreen.main.bounds)
        w.rootViewController = WebViewController()
        w.makeKeyAndVisible()
        window = w
        return true
    }
}

// MARK: - 极简本地 HTTP 服务
/// 用 http://127.0.0.1:PORT 提供 index.html，页面因此拥有真正的 http 源，
/// localStorage / 缓存 / getUserMedia 全部按正常网站规则持久化，
/// 不会像 file:// 那样一关 App 就丢数据。
final class LocalServer {
    private var listener: NWListener?
    private let port: UInt16
    private let html: Data
    private var started = false

    init(port: UInt16, html: Data) {
        self.port = port
        self.html = html
    }

    func start() -> Bool {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return false }
        do {
            let l = try NWListener(using: .tcp, on: nwPort)
            l.newConnectionHandler = { [weak self] conn in self?.handle(conn) }
            l.stateUpdateHandler = { _ in }
            l.start(queue: .global(qos: .userInitiated))
            listener = l
            started = true
            return true
        } catch {
            return false
        }
    }

    private func handle(_ conn: NWConnection) {
        conn.start(queue: .global(qos: .userInitiated))
        conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, _, _ in
            guard let self = self, let data = data, !data.isEmpty,
                  let head = String(data: data, encoding: .utf8) else {
                conn.cancel(); return
            }
            let firstLine = head.split(separator: "\r\n").first.map(String.init) ?? ""
            let parts = firstLine.split(separator: " ")
            let path = parts.count > 1 ? String(parts[1]) : "/"
            let ok = path == "/" || path.hasPrefix("/index") || path.hasPrefix("/?")
            let body = ok ? self.html : Data("not found".utf8)
            var resp = "HTTP/1.1 \(ok ? "200 OK" : "404 Not Found")\r\n"
            resp += "Content-Type: text/html; charset=utf-8\r\n"
            resp += "Content-Length: \(body.count)\r\n"
            resp += "Cache-Control: no-store\r\n"
            resp += "Connection: close\r\n\r\n"
            var out = Data(resp.utf8)
            out.append(body)
            conn.send(content: out, completion: .contentProcessed { _ in conn.cancel() })
        }
    }
}

final class WebViewController: UIViewController, WKUIDelegate, WKNavigationDelegate,
                               WKScriptMessageHandler {

    private var webView: WKWebView!
    private var server: LocalServer?
    private let serverPort: UInt16 = 18099
    private let dbKey = "palmdesk.db.v1"

    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .all }

    private var htmlData: Data? {
        guard let p = Bundle.main.path(forResource: "index", ofType: "html") else { return nil }
        return try? Data(contentsOf: URL(fileURLWithPath: p))
    }

    override func loadView() {
        let cfg = WKWebViewConfiguration()
        cfg.allowsInlineMediaPlayback = true
        cfg.mediaTypesRequiringUserActionForPlayback = []
        cfg.websiteDataStore = .default()
        cfg.userContentController.add(self, name: "palmStore")

        webView = WKWebView(frame: .zero, configuration: cfg)
        webView.uiDelegate = self
        webView.navigationDelegate = self
        webView.isOpaque = true
        webView.backgroundColor = .black
        webView.scrollView.backgroundColor = .black
        webView.scrollView.bounces = false
        webView.allowsBackForwardNavigationGestures = false
        if #available(iOS 16.4, *) {
            webView.isInspectable = true
        }
        view = webView
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        UIApplication.shared.isIdleTimerDisabled = true
        UIApplication.shared.applicationSupportsShakeToEdit = false

        guard let data = htmlData else {
            showFatal("缺少 index.html")
            return
        }

        let s = LocalServer(port: serverPort, html: data)
        if s.start() {
            server = s
            // 等一个极短的瞬间让 listener 就绪，再发请求
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                self?.loadHome()
            }
        } else {
            // 端口被占时退回 loadHTMLString + http baseURL（同样带 http 源）
            if let html = String(data: data, encoding: .utf8) {
                let base = URL(string: "http://127.0.0.1:\(serverPort)/")!
                webView.loadHTMLString(html, baseURL: base)
            }
        }
    }

    private func loadHome() {
        let url = URL(string: "http://127.0.0.1:\(serverPort)/")!
        var req = URLRequest(url: url)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        webView.load(req)
    }

    private func showFatal(_ msg: String) {
        let a = UIAlertController(title: "掌屏", message: msg, preferredStyle: .alert)
        a.addAction(UIAlertAction(title: "好", style: .default))
        present(a, animated: true)
    }

    // MARK: - 原生持久化桥（localStorage 之外的第二道保险）
    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        guard message.name == "palmStore", let body = message.body as? String else { return }
        if body.contains("\"op\":\"pull\"") {
            let saved = UserDefaults.standard.string(forKey: dbKey) ?? "null"
            let js = "try{window.palmDBPull(\(saved));}catch(e){}"
            webView.evaluateJavaScript(js, completionHandler: nil)
        } else {
            UserDefaults.standard.set(body, forKey: dbKey)
        }
    }

    // MARK: - 弹窗代理（页面用 alert/confirm 时不要静默失败）
    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        let a = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        a.addAction(UIAlertAction(title: "好", style: .default) { _ in completionHandler() })
        present(a, animated: true)
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        let a = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        a.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in completionHandler(false) })
        a.addAction(UIAlertAction(title: "确定", style: .default) { _ in completionHandler(true) })
        present(a, animated: true)
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String,
                 defaultText: String?, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping (String?) -> Void) {
        let a = UIAlertController(title: nil, message: prompt, preferredStyle: .alert)
        a.addTextField { tf in tf.text = defaultText }
        a.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in completionHandler(nil) })
        a.addAction(UIAlertAction(title: "确定", style: .default) { _ in
            completionHandler(a.textFields?.first?.text)
        })
        present(a, animated: true)
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = navigationAction.request.url {
            webView.load(URLRequest(url: url))
        }
        return nil
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        // 页面每次加载完都拉一次原生存的数据，保证换 origin / 清缓存后也能恢复
        let js = "try{window.palmBridgePush&&window.palmBridgePush();}catch(e){}"
        webView.evaluateJavaScript(js, completionHandler: nil)
    }
}
