// Spike 0450, never shipped: the smallest System Settings module (KCM) of Linux Hello. All it
// does is be the plugin KCMUtils loads; the page is QML in the resources (qrc:/kcm/kcm_linuxhello/).
#include <KPluginFactory>
#include <KQuickConfigModule>

class LinuxHelloKcm : public KQuickConfigModule
{
    Q_OBJECT
public:
    LinuxHelloKcm(QObject *parent, const KPluginMetaData &data)
        : KQuickConfigModule(parent, data)
    {
        setButtons(NoAdditionalButton);
    }
};

K_PLUGIN_CLASS_WITH_JSON(LinuxHelloKcm, "kcm_linuxhello.json")

#include "kcm_linuxhello.moc"
