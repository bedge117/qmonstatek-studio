/*
 * app_switcher.h — Locate and hand off to the classic qMonstatek desktop app.
 *
 * Studio and qMonstatek intentionally remain separate applications: a user can
 * run both at once for two different M1 devices.  This helper only launches the
 * other app when the user explicitly requests a handoff, preserving the current
 * serial port as a command-line hint.
 */

#ifndef APP_SWITCHER_H
#define APP_SWITCHER_H

#include <QObject>
#include <QString>

class AppSwitcher : public QObject {
    Q_OBJECT

public:
    explicit AppSwitcher(QObject *parent = nullptr);

    Q_INVOKABLE bool qMonstatekInstalled() const;
    Q_INVOKABLE QString qMonstatekExecutable() const;

    // Starts qMonstatek with --port when a USB M1 is selected, then exits Studio.
    // Returns false and emits launchError if a suitable qMonstatek executable is
    // not present or Windows refuses to start it.
    Q_INVOKABLE bool launchQMonstatekAndQuit(const QString &portName);

signals:
    void launchError(const QString &message);

private:
    QString locateQMonstatek() const;
};

#endif // APP_SWITCHER_H
