/*
 * main.cpp — qMonstatek application entry point
 */

#include <QApplication>
#include <QQmlApplicationEngine>
#include <QQmlContext>
#include <QQuickStyle>
#include <QIcon>
#include <QDebug>
#include <cstdio>
#include <QStandardPaths>
#include <QDir>
#include <QtQml>
#ifdef Q_OS_WIN
#include <QWindow>
#include <windows.h>
#include <dwmapi.h>
#endif

#include "device/m1_device.h"
#include "device/screen_canvas.h"
#include "protocol/rpc_frame.h"
#include "device/log_model.h"
#include "ui_settings.h"
#include "transport/mdns_discovery.h"
#include "updater/github_checker.h"
#include "updater/app_switcher.h"
#include "updater/self_updater.h"
#include "updater/dfu_flasher.h"
#include "updater/swd_recovery.h"

static FILE *s_logFile = nullptr;

static void msgHandler(QtMsgType type, const QMessageLogContext &ctx, const QString &msg)
{
    Q_UNUSED(ctx);
    const char *tag = "";
    switch (type) {
    case QtDebugMsg:    tag = "DBG"; break;
    case QtInfoMsg:     tag = "INF"; break;
    case QtWarningMsg:  tag = "WRN"; break;
    case QtCriticalMsg: tag = "ERR"; break;
    case QtFatalMsg:    tag = "FTL"; break;
    }

    // Write to log file
    if (s_logFile) {
        fprintf(s_logFile, "[%s] %s\n", tag, msg.toUtf8().constData());
        fflush(s_logFile);
    }

    // Feed the in-app log model
    LogModel *lm = globalLogModel();
    if (lm) {
        lm->append(QStringLiteral("[%1] %2").arg(tag, msg));
    }
}

int main(int argc, char *argv[])
{
#ifdef Q_OS_LINUX
    /* Force Qt's built-in file dialog on Linux to avoid crashes when the
     * native freedesktop.org D-Bus file chooser is unavailable (common in
     * AppImage environments). */
    qputenv("QT_QPA_NO_NATIVE_FILE_DIALOG", "1");
#endif

    QApplication app(argc, argv);
    app.setApplicationName("qMonstatek Studio");
    app.setOrganizationName("Monstatek");
    app.setApplicationVersion("1.0.0");

    // Open log file in temp directory (avoids write permission issues in Program Files).
    // Distinct name from the classic app so the two don't clobber each other's log.
    QString logPath = QDir::tempPath() + "/qmstudio.log";
    s_logFile = fopen(logPath.toLocal8Bit().constData(), "w");

    qInstallMessageHandler(msgHandler);
    if (s_logFile) {
        fprintf(s_logFile, "qMonstatek: starting... (log file active)\n");
        fflush(s_logFile);
    }
    app.setWindowIcon(QIcon(":/icons/logo.png"));

    QQuickStyle::setStyle("Material");

    // Allow rpc::Frame + QImage to cross the worker→GUI thread boundary via
    // queued signal/slot connections (COMMS_REBUILD_SPEC §7).
    qRegisterMetaType<rpc::Frame>("rpc::Frame");

    // Push-render item for the screen mirror (replaces the image-provider pull).
    qmlRegisterType<ScreenCanvas>("Monstatek.Backend", 1, 0, "ScreenCanvas");

    // Create backend objects
    M1Device device;
    // Update sources are hardcoded to the M1OS product family — no user-selectable
    // repos. M1 firmware -> M1OS, ESP brain -> shared m1-esp32-brain, the desktop
    // app self-updates from qmonstatek-studio.
    GithubChecker githubChecker;
    githubChecker.setRepoUrl("bedge117/M1OS");
    GithubChecker appUpdateChecker;
    appUpdateChecker.setRepoUrl("bedge117/qmonstatek-studio");
    GithubChecker classicAppChecker;
    classicAppChecker.setRepoUrl("bedge117/qMonstatek");
    GithubChecker esp32Checker;
    esp32Checker.setRepoUrl("bedge117/m1-esp32-brain");
    GithubChecker catalogChecker;                        // App Catalog (m1os-sdk app releases)
    catalogChecker.setRepoUrl("bedge117/m1os-sdk");
    SelfUpdater selfUpdater;
    AppSwitcher appSwitcher;
    DfuFlasher dfuFlasher;
    SwdRecovery swdRecovery;
    MdnsDiscovery mdnsDiscovery;
    device.setMdnsDiscovery(&mdnsDiscovery);   // WiFi auto-reconnect re-resolve
    LogModel logModel;
    setGlobalLogModel(&logModel);
    UiSettings uiSettings;

    // Set up QML engine
    QQmlApplicationEngine engine;

    // Expose backend to QML
    engine.rootContext()->setContextProperty("m1device", &device);
    engine.rootContext()->setContextProperty("githubChecker", &githubChecker);
    engine.rootContext()->setContextProperty("appUpdateChecker", &appUpdateChecker);
    engine.rootContext()->setContextProperty("classicAppChecker", &classicAppChecker);
    engine.rootContext()->setContextProperty("appSwitcher", &appSwitcher);
    engine.rootContext()->setContextProperty("esp32Checker", &esp32Checker);
    engine.rootContext()->setContextProperty("catalogChecker", &catalogChecker);
    engine.rootContext()->setContextProperty("selfUpdater", &selfUpdater);
    engine.rootContext()->setContextProperty("dfuFlasher", &dfuFlasher);
    engine.rootContext()->setContextProperty("swdRecovery", &swdRecovery);
    engine.rootContext()->setContextProperty("deviceDiscovery", device.discovery());
    engine.rootContext()->setContextProperty("mdnsDiscovery", &mdnsDiscovery);
    engine.rootContext()->setContextProperty("appLog", &logModel);
    engine.rootContext()->setContextProperty("uiSettings", &uiSettings);

    // Load main QML
    const QUrl url(QStringLiteral("qrc:/QMonstatek/qml/main.qml"));

    QObject::connect(
        &engine, &QQmlApplicationEngine::objectCreationFailed,
        &app, []() {
            QCoreApplication::exit(-1);
        },
        Qt::QueuedConnection);
    engine.load(url);

    if (engine.rootObjects().isEmpty()) {
        return -1;
    }

#ifdef Q_OS_WIN
    // Native Windows 11 rounded corners on the frameless window (soft no-op on
    // Windows 10 and earlier). Rounds the outer window so it doesn't read as a
    // sharp XP-era rectangle.
    if (auto *win = qobject_cast<QWindow *>(engine.rootObjects().first())) {
        const HWND hwnd = reinterpret_cast<HWND>(win->winId());
        const DWORD DWMWA_CORNER_PREFERENCE = 33; // DWMWA_WINDOW_CORNER_PREFERENCE
        const DWORD DWMWCP_ROUND = 2;
        DwmSetWindowAttribute(hwnd, DWMWA_CORNER_PREFERENCE,
                              &DWMWCP_ROUND, sizeof(DWMWCP_ROUND));
    }
#endif

    return app.exec();
}
