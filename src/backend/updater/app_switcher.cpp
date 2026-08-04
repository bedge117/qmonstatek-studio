/* app_switcher.cpp — qMonstatek handoff helper. */

#include "app_switcher.h"

#include <QCoreApplication>
#include <QDir>
#include <QFileInfo>
#include <QProcess>
#include <QSettings>
#include <QSet>

namespace {

QString validCandidate(const QString &path)
{
    const QFileInfo candidate(path);
    if (!candidate.exists() || !candidate.isFile())
        return {};

    // Studio now ships as qmstudio.exe and the classic app as qmonstatek.exe, so
    // the names differ — but keep this guard anyway so a renamed/portable copy of
    // Studio can never be mistaken for qMonstatek.
    const QFileInfo self(QCoreApplication::applicationFilePath());
    if (candidate.canonicalFilePath() == self.canonicalFilePath())
        return {};

    return candidate.absoluteFilePath();
}

void addInstallCandidate(QStringList &paths, const QString &base)
{
    if (!base.isEmpty())
        paths.append(QDir(base).filePath("qmonstatek.exe"));
}

} // namespace

AppSwitcher::AppSwitcher(QObject *parent)
    : QObject(parent)
{
}

QString AppSwitcher::locateQMonstatek() const
{
    QStringList candidates;

    // Useful for portable/developer setups and harmless for installed builds.
    const QString overridePath = qEnvironmentVariable("QM_APP_PATH");
    if (!overridePath.isEmpty())
        candidates.append(overridePath);

    // A side-by-side portable layout is convenient for development and release
    // zips: .../qMonstatek Studio/qmstudio.exe -> ../qMonstatek/qmonstatek.exe.
    const QDir studioDir(QCoreApplication::applicationDirPath());
    addInstallCandidate(candidates, studioDir.absoluteFilePath("../qMonstatek"));
    // Local build/deploy layouts keep the products in sibling repositories.
    // These are fallbacks only; an installed qMonstatek found in the registry
    // above always wins.
    addInstallCandidate(candidates, studioDir.absoluteFilePath("../../qMonstatek/deploy"));
    addInstallCandidate(candidates, studioDir.absoluteFilePath("../../../qMonstatek/build/src"));

#ifdef Q_OS_WIN
    // The classic app has a stable, distinct Inno Setup AppId. Use the installed
    // location after nearby portable/build copies, so a Studio deploy test does
    // not silently start an older Program Files qMonstatek.
    const QString uninstallKey =
        "HKEY_LOCAL_MACHINE\\SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\Uninstall"
        "\\{B8E7D3A1-4F2C-4E8A-9D6B-1A3C5F7E9B2D}_is1";
    const QSettings uninstall(uninstallKey, QSettings::NativeFormat);
    addInstallCandidate(candidates, uninstall.value("InstallLocation").toString());

    // Fallback for a normal Inno default install, including 32-bit installs on
    // a 64-bit host. Duplicates are removed below.
    addInstallCandidate(candidates, qEnvironmentVariable("ProgramW6432") + "/qMonstatek");
    addInstallCandidate(candidates, qEnvironmentVariable("ProgramFiles") + "/qMonstatek");
    addInstallCandidate(candidates, qEnvironmentVariable("ProgramFiles(x86)") + "/qMonstatek");
#endif

    QSet<QString> seen;
    for (const QString &candidate : candidates) {
        const QString normalized = QDir::cleanPath(candidate);
        if (seen.contains(normalized))
            continue;
        seen.insert(normalized);
        const QString valid = validCandidate(normalized);
        if (!valid.isEmpty())
            return valid;
    }

    return {};
}

bool AppSwitcher::qMonstatekInstalled() const
{
    return !locateQMonstatek().isEmpty();
}

QString AppSwitcher::qMonstatekExecutable() const
{
    return locateQMonstatek();
}

bool AppSwitcher::launchQMonstatekAndQuit(const QString &portName)
{
    const QString executable = locateQMonstatek();
    if (executable.isEmpty()) {
        emit launchError("qMonstatek is not installed. Download it to manage classic C3 firmware.");
        return false;
    }

    QStringList arguments;
    if (!portName.trimmed().isEmpty())
        arguments << "--port" << portName.trimmed();

    if (!QProcess::startDetached(executable, arguments,
                                 QFileInfo(executable).absolutePath())) {
        emit launchError("Could not start qMonstatek.");
        return false;
    }

    QCoreApplication::quit();
    return true;
}
