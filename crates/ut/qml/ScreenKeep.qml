import QtQuick 2.4
import QtSystemInfo 5.0

Item {
    property bool keepOn: false
    ScreenSaver {
        screenSaverEnabled: !keepOn
    }
}
