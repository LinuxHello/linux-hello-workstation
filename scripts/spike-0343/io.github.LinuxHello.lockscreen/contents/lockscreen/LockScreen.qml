// Spike 0343, never shipped: a lock screen for kscreenlocker that is KDE's own lock screen, loaded
// whole from Plasma's desktop shell package, with Linux Hello's method tiles (the Auth Prompt, fed
// by the Agent Link) laid over its top. It changes no KDE file and copies none.
import QtQuick
import io.github.LinuxHello.AgentLink
import io.github.LinuxHello.AuthPrompt

Item {
    id: root
    // The same properties and signals as KDE's LockScreen.qml: kscreenlocker looks for them on the
    // root item, and KDE's LockScreenUi.qml reaches them as `root`.
    property bool debug: false
    property string notification
    signal clearPassword()
    signal notificationRepeated()
    property bool viewVisible: false
    property bool suspendToRamSupported: false
    property bool suspendToDiskSupported: false
    signal suspendToDisk()
    signal suspendToRam()

    LayoutMirroring.enabled: Application.layoutDirection === Qt.RightToLeft
    LayoutMirroring.childrenInherit: true
    implicitWidth: 800
    implicitHeight: 600

    // KDE's lock screen, by its path in Plasma's own package: its field, clock, user switch, media
    // controls, keyboard layout and on-screen keyboard all stay KDE's.
    Loader {
        id: kde
        anchors.fill: parent
        source: "file:///usr/share/plasma/shells/org.kde.plasma.desktop/contents/lockscreen/LockScreenUi.qml"
        onStatusChanged: if (status === Loader.Error) console.warn("lh-spike: KDE's LockScreenUi.qml did not load")
    }

    AgentLink {
        id: link
        Component.onCompleted: { ping(); watch(); console.info("lh-spike: watching, reachable=" + reachable) }
        onStateJsonChanged: console.info("lh-spike: state " + stateJson)
    }

    AuthPrompt {
        id: prompt
        objectName: "lh-auth-prompt"
        anchors.horizontalCenter: parent.horizontalCenter
        y: Math.round(parent.height * 0.08)
        z: 10
        agentState: {
            const s = link.stateJson ? JSON.parse(link.stateJson) : null
            return s || { reachable: link.reachable, available: [], active: [], outcomes: {},
                          result: "", reason: "", retryAfter: 0, conditions: [], purpose: "unlock" }
        }
    }

    // KDE starts its password service only on the first key or mouse move. Board C shows the
    // methods live from the moment the screen appears, so start it at once.
    Component.onCompleted: {
        console.info("lh-spike: LockScreen.qml of io.github.LinuxHello.lockscreen loaded")
        authenticator.startAuthenticating()
    }
    Connections {
        target: authenticator
        function onPromptForSecretChanged() { console.info("lh-spike: question " + authenticator.prompt) }
        function onInfoMessageChanged() { console.info("lh-spike: info " + authenticator.infoMessage) }
        function onErrorMessageChanged() { console.info("lh-spike: error " + authenticator.errorMessage) }
        function onSucceeded() { console.info("lh-spike: succeeded") }
        function onFailed(kind) { console.info("lh-spike: failed kind=" + kind) }
    }
}
