import QtQuick
import QtQuick.Controls as QQC2
import org.kde.kirigami as Kirigami
import org.kde.kcmutils as KCM
import io.github.LinuxHello.AgentLink

KCM.SimpleKCM {
    AgentLink { id: link; Component.onCompleted: { ping(); console.info("lh-kcm: page loaded") } }
    Kirigami.FormLayout {
        QQC2.Label {
            Kirigami.FormData.label: "Linux Hello:"
            text: link.reachable ? "The Agent answers" : "The Agent does not answer"
            onTextChanged: () => console.info("lh-kcm: " + text)
        }
    }
}
