import AppKit
import Foundation

enum MainMenu {
    /// Every action the menus send, in one value: `install` stays a two-argument call, and a new
    /// item cannot silently shift a dozen positional selectors.
    struct Actions {
        let settings: Selector
        let report: Selector
        let checkForUpdates: Selector
        let restart: Selector
        let suspend: Selector
        let shutdown: Selector
        let forceQuit: Selector
        let fullscreen: Selector
        let grab: Selector
        let overlay: Selector
        let metalHUD: Selector
    }

    static func install(target: AnyObject, actions: Actions) {
        let main = NSMenu()
        let appItem = NSMenuItem()
        main.addItem(appItem)
        let appMenu = NSMenu()
        appItem.submenu = appMenu
        // Titled by the target's validateMenuItem ("Update Available: X.Y…" once one was found).
        appMenu.addItem(item("Check for Updates…", actions.checkForUpdates, target))
        appMenu.addItem(.separator())
        appMenu.addItem(item("Settings…", actions.settings, target, key: ","))
        appMenu.addItem(item("Report a Problem…", actions.report, target))
        appMenu.addItem(.separator())
        // Ctrl+Cmd+S also works while the VM window has the keyboard (WindowController.processKey).
        let suspendItem = item(LocalizedStringResource("Suspend", comment: "App menu: freeze the VM in memory"), actions.suspend, target, key: "s")
        suspendItem.keyEquivalentModifierMask = [.command, .control]
        appMenu.addItem(suspendItem)
        appMenu.addItem(item("Restart VM", actions.restart, target))
        appMenu.addItem(item("Shut Down SteamOS", actions.shutdown, target))
        appMenu.addItem(item("Force Quit", actions.forceQuit, target))
        appMenu.addItem(.separator())
        // Lifecycle.applicationShouldTerminate decides (shut down; asks first while suspended).
        // While the VM window has the keyboard, Cmd+Q goes to the guest like every key.
        appMenu.addItem(NSMenuItem(title: String(localized: "Quit FX Steam Launcher"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        addEditAndWindowMenus(main)
        let viewItem = NSMenuItem()
        main.insertItem(viewItem, at: 2)
        let viewMenu = NSMenu(title: String(localized: "View", comment: "Menu for display controls"))
        viewItem.submenu = viewMenu
        viewMenu.addItem(item("Toggle Full Screen (Ctrl+Cmd+F)", actions.fullscreen, target))
        viewMenu.addItem(item("Grab Pointer (Ctrl+Cmd+G; Ctrl+Option releases)", actions.grab, target))
        viewMenu.addItem(item("Show Boot Progress", actions.overlay, target))
        // Ticked by the target's validateMenuItem (follows Settings > Display and Ctrl+Cmd+P).
        viewMenu.addItem(item("Show Metal Performance HUD (Ctrl+Cmd+P)", actions.metalHUD, target))
        adoptHUDMenuItems(target: target, metalHUD: actions.metalHUD)
        let help = NSMenu(title: String(localized: "Help", comment: "Application help menu"))
        help.addItem(item("Report a Problem…", actions.report, target))
        let helpItem = NSMenuItem()
        helpItem.submenu = help
        main.addItem(helpItem)
        NSApp.mainMenu = main
        NSApp.helpMenu = help
    }

    /// App menu with Settings… and Quit only (first-run sheet, --selftest-settings).
    static func installMinimal(settings: (Selector, AnyObject)? = nil) {
        let main = NSMenu()
        let appItem = NSMenuItem()
        main.addItem(appItem)
        let appMenu = NSMenu()
        appItem.submenu = appMenu
        if let (action, target) = settings { appMenu.addItem(item("Settings…", action, target, key: ",")) }
        appMenu.addItem(NSMenuItem(title: String(localized: "Quit FX Steam Launcher"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        addEditAndWindowMenus(main)
        NSApp.mainMenu = main
    }

    /// Standard Edit (text fields in Settings) and Window (Cmd+W closes Settings) menus.
    private static func addEditAndWindowMenus(_ main: NSMenu) {
        let edit = NSMenu(title: String(localized: "Edit", comment: "Standard text editing menu"))
        let entries: [(LocalizedStringResource, Selector, String)] = [
            ("Undo", Selector(("undo:")), "z"), ("Redo", Selector(("redo:")), "Z"),
            ("Cut", #selector(NSText.cut(_:)), "x"), ("Copy", #selector(NSText.copy(_:)), "c"),
            ("Paste", #selector(NSText.paste(_:)), "v"),
            ("Select All", #selector(NSText.selectAll(_:)), "a"),
        ]
        for (title, action, key) in entries {
            edit.addItem(NSMenuItem(title: String(localized: title), action: action, keyEquivalent: key))
        }
        let editItem = NSMenuItem()
        editItem.submenu = edit
        main.addItem(editItem)
        let window = NSMenu(title: String(localized: "Window", comment: "Standard window management menu"))
        window.addItem(NSMenuItem(title: String(localized: "Close", comment: "Menu command: close the window"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w"))
        window.addItem(NSMenuItem(title: String(localized: "Minimize"), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m"))
        let windowItem = NSMenuItem()
        windowItem.submenu = window
        main.addItem(windowItem)
        NSApp.windowsMenu = window
    }

    /// libMTLHud (loaded by MTL_HUD_ENABLED=1, main.swift) adds a menu of its own once the HUD
    /// attaches, with "Enable HUD": that item flips the library's global switch, which the HUD
    /// mode the launcher sets on each layer (VMView.applyHUD) overrides, so it did nothing. It
    /// drives the launcher's setting instead (one HUD, one state, ticked and titled by
    /// validateMenuItem like the View menu item; the library's own "Enable"/"Hide HUD" title
    /// would contradict the tick). Its Cmd-F9 never worked: AppKit drops the function-key
    /// modifier the library asks for (the warning it logs at every start, before the item
    /// reaches a menu), so the key equivalent goes too.
    ///
    /// The library adds the item before it sets its target, then adds the rest of its submenu
    /// and finally the submenu's item to the main menu: every addition re-scans the menu it went
    /// into with its submenus, now and once more after the library's current call returns, so
    /// the item is adopted whatever order the library builds the menu in.
    static let adoptedHUDItemTag = 0x4855
    private static var hudMenuObserver: NSObjectProtocol?
    private static func adoptHUDMenuItems(target: AnyObject, metalHUD: Selector) {
        let toggle = NSSelectorFromString("toggleEnabled:")
        func adopt(in menu: NSMenu) {
            for i in menu.items {
                if let sub = i.submenu { adopt(in: sub) }
                guard i.action == toggle, let handler = NSClassFromString("HUDKeyboardEventHandler"),
                      (i.target as AnyObject?)?.isKind(of: handler) == true else { continue }
                i.target = target
                i.action = metalHUD
                i.tag = adoptedHUDItemTag
                i.keyEquivalent = ""
                i.keyEquivalentModifierMask = []
                log("menu: libMTLHud's \"\(i.title)\" drives the Metal Performance HUD setting")
            }
        }
        hudMenuObserver = NotificationCenter.default.addObserver(forName: NSMenu.didAddItemNotification, object: nil, queue: .main) { n in
            guard let menu = n.object as? NSMenu else { return }
            adopt(in: menu)
            DispatchQueue.main.async { adopt(in: menu) }
        }
    }

    private static func item(_ title: LocalizedStringResource, _ action: Selector, _ target: AnyObject, key: String = "") -> NSMenuItem {
        let i = NSMenuItem(title: String(localized: title), action: action, keyEquivalent: key)
        i.target = target
        return i
    }
}
