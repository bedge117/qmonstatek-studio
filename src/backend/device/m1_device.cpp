/*
 * m1_device.cpp — Main M1 device facade implementation
 */

#include "m1_device.h"
#include "protocol/rpc_protocol.h"
#include "protocol/crc16.h"

#include <QDebug>
#include <QCoreApplication>
#include <QDir>
#include <QDirIterator>
#include <QFile>
#include <QFileInfo>
#include <QDateTime>
#include <QJsonArray>
#include <QJsonObject>
#include <QCryptographicHash>
#include <QUrl>
#include <QSettings>
#include <cstring>

// Max consecutive WiFi TCP auto-reconnect attempts before giving up (§7).
static constexpr int WIFI_RECONNECT_MAX = 8;
static constexpr int SERIAL_RECONNECT_MAX = 12;

namespace {

constexpr qint64 ESP_APP_MAX_SIZE = 1600 * 1024;
constexpr int ESP_PARTITION_TABLE_OFFSET = 0x8000;
constexpr int ESP_PARTITION_TABLE_MARKER_SIZE = 2;

struct EspImageInspection {
    enum class Type { Unknown, Factory, AppOnly };

    Type type = Type::Unknown;
    bool valid = false;
    int recommendedFlashAddr = -1;
    QString detail;
};

EspImageInspection inspectEspImageBytes(const QByteArray &data, qint64 fileSize)
{
    const auto byteAt = [&data](int offset) -> uint8_t {
        return offset >= 0 && offset < data.size()
                   ? static_cast<uint8_t>(data.at(offset))
                   : 0;
    };

    const bool hasEspHeader = byteAt(0) == 0xE9;
    const bool hasPartitionTable = data.size() >= ESP_PARTITION_TABLE_OFFSET + ESP_PARTITION_TABLE_MARKER_SIZE
                                   && byteAt(ESP_PARTITION_TABLE_OFFSET) == 0xAA
                                   && byteAt(ESP_PARTITION_TABLE_OFFSET + 1) == 0x50;

    if (hasEspHeader && hasPartitionTable) {
        return { EspImageInspection::Type::Factory, true, 0x00000,
                 QStringLiteral("Factory image detected (bootloader and partition table found). ")
                 + QStringLiteral("It must flash at 0x00000.") };
    }

    if (hasEspHeader) {
        if (fileSize > ESP_APP_MAX_SIZE) {
            return { EspImageInspection::Type::AppOnly, false, 0x60000,
                     QString("App-only image structure detected, but the file is %1 KB. ")
                     .arg(fileSize / 1024)
                     + QStringLiteral("App-only images must be under 1600 KB.") };
        }
        return { EspImageInspection::Type::AppOnly, true, 0x60000,
                 QStringLiteral("App-only image detected. It must flash at 0x60000.") };
    }

    return { EspImageInspection::Type::Unknown, false, -1,
             QStringLiteral("This file is not a recognizable ESP32 image (missing 0xE9 header at 0x00000).") };
}

QVariantMap toVariantMap(const EspImageInspection &inspection)
{
    QString type;
    switch (inspection.type) {
    case EspImageInspection::Type::Factory: type = QStringLiteral("factory"); break;
    case EspImageInspection::Type::AppOnly: type = QStringLiteral("app"); break;
    case EspImageInspection::Type::Unknown: type = QStringLiteral("unknown"); break;
    }

    return {
        { QStringLiteral("type"), type },
        { QStringLiteral("valid"), inspection.valid },
        { QStringLiteral("recommendedFlashAddr"), inspection.recommendedFlashAddr },
        { QStringLiteral("detail"), inspection.detail }
    };
}

} // namespace

M1Device::M1Device(QObject *parent)
    : QObject(parent)
{
    // Default transport is serial (USB)
    setTransport(&m_serialTransport);

    // Default log-to-file path (next to the exe — the previous always-on location).
    // Logging is OFF by default now; the user opts in via the Debug Terminal toggle.
    m_logFilePath = QCoreApplication::applicationDirPath() + "/m1_uart.log";

    // Restore the log-to-file preference (path + on/off) from a previous session.
    {
        QSettings s;
        m_logFilePath = s.value(QStringLiteral("logging/filePath"), m_logFilePath).toString();
        if (s.value(QStringLiteral("logging/enabled"), false).toBool())
            setLogToFile(true);   // reopens the file so capture resumes at launch
        m_deviceLogVerbose = s.value(QStringLiteral("logging/deviceVerbose"), false).toBool();
    }

    // Wire codec → frame handler
    connect(&m_codec, &rpc::FrameCodec::frameReady,
            this, &M1Device::onFrameReceived);

    // Menu-config write: writeMenuConfig() stages the file and uploads it straight
    // to 0:/System/menu.cfg (the firmware creates 0:/System if missing). Uploads are
    // serialized, so a single in-flight flag unambiguously maps this upload's
    // completion/failure to the menu config without confusing it with other uploads.
    connect(this, &M1Device::fileUploadComplete, this, [this]() {
        if (m_menuCfgUploading) {
            m_menuCfgUploading = false;
            emit menuConfigSaved();
        }
    });
    connect(this, &M1Device::fileOperationError, this, [this](const QString &) {
        m_menuCfgUploading = false;   // menu.cfg upload failed -> no "saved"
    });

    // Wire device discovery
    connect(&m_discovery, &DeviceDiscovery::deviceFound,
            this, &M1Device::onDeviceFound);
    connect(&m_discovery, &DeviceDiscovery::deviceLost,
            this, &M1Device::onDeviceLost);

    // Periodic ping for connection health.  An open COM handle only tells us
    // that Windows still owns the device node; it does not prove that the M1
    // CDC/RPC path is alive.
    connect(&m_pingTimer, &QTimer::timeout, this, [this]() {
        if (!isConnected() || m_keepaliveSuspended)
            return;

        const bool wifi = m_transport && m_transport->transportName() == "WiFi";
        const bool usb = m_transport && m_transport->transportName() == "USB";
        if (wifi || usb) {
            m_missedPongs++;
            const qint64 idle = QDateTime::currentMSecsSinceEpoch() - m_lastInboundMs;
            if (m_missedPongs >= 6 || idle > 20000) {
                qWarning() << (usb ? "USB" : "WiFi")
                           << "link unresponsive (missedPongs=" << m_missedPongs
                           << " idleMs=" << idle << ") — disconnecting";
                if (m_screenStreaming)
                    stopScreenStream();
                // A close drives the existing transport-specific reconnect path.
                m_transport->close();
                return;
            }
        }
        // CRC-dialect discovery: until a validated reply latches the device's
        // dialect, alternate TX each ping so we find whether it speaks the
        // correct or the legacy (old-firmware) CRC. No-ops once latched.
        if (!rpc::crcDialectLocked()) {
            rpc::setTxCrcDialect(rpc::txCrcDialect() == rpc::CrcDialect::Correct
                                     ? rpc::CrcDialect::Legacy
                                     : rpc::CrcDialect::Correct);
        }
        m_lastPingTime = QDateTime::currentMSecsSinceEpoch();
        sendCommand(rpc::CMD_PING);
    });

    // WiFi TCP auto-reconnect/backoff (COMMS_REBUILD_SPEC §7).
    m_wifiReconnectTimer.setSingleShot(true);
    connect(&m_wifiReconnectTimer, &QTimer::timeout,
            this, &M1Device::tryWifiReconnect);

    // Serial reconnect is deliberately independent of DeviceDiscovery's
    // deviceFound edge. During a USB reset Windows can publish the old COM name
    // before it can be opened; retrying the same port after a short settle time
    // is the reliable way to survive bank swaps and normal reboots.
    m_serialReconnectTimer.setSingleShot(true);
    connect(&m_serialReconnectTimer, &QTimer::timeout,
            this, &M1Device::trySerialReconnect);

    // FW update timeout (15s for START which includes bank erase, 10s for data/finish)
    m_fwUpdateTimeout.setSingleShot(true);
    connect(&m_fwUpdateTimeout, &QTimer::timeout, this, [this]() {
        if (m_fwUpdateState != FwUpdateState::Idle) {
            QString state;
            switch (m_fwUpdateState) {
            case FwUpdateState::WaitingStartAck: state = "erase/start"; break;
            case FwUpdateState::SendingData:     state = "data transfer"; break;
            case FwUpdateState::WaitingFinishAck: state = "finish"; break;
            default: state = "unknown"; break;
            }
            qWarning() << "FW update timeout during" << state;
            m_fwUpdateState = FwUpdateState::Idle;
            m_fwUpdateData.clear();
            resumeKeepaliveIfIdle();

            // If we never got valid device info, the firmware likely doesn't
            // support RPC (e.g. stock Monstatek firmware).
            if (m_deviceInfo.fwMajor == 0 && m_deviceInfo.fwMinor == 0 &&
                m_deviceInfo.c3Revision == 0) {
                emit fwUpdateError(
                    "The device firmware does not support over-the-air updates.\n\n"
                    "Use the DFU Flash page to install compatible firmware via USB DFU mode.");
            } else {
                emit fwUpdateError(
                    "Timeout waiting for device response during " + state +
                    ".\nRestart the device and try again.");
            }
        }
    });

    // ESP32 update timeout
    m_espUpdateTimeout.setSingleShot(true);
    connect(&m_espUpdateTimeout, &QTimer::timeout, this, [this]() {
        if (m_espUpdateState != EspUpdateState::Idle) {
            QString state;
            switch (m_espUpdateState) {
            case EspUpdateState::WaitingStartAck: state = "start"; break;
            case EspUpdateState::SendingData:     state = "data transfer"; break;
            case EspUpdateState::WaitingFinishAck: state = "finish"; break;
            default: state = "unknown"; break;
            }
            qWarning() << "ESP32 update timeout during" << state;
            // Tell M1 to clean up (restore GPIO, reset ESP32, etc.)
            // even though the flash failed — prevents M1 getting stuck.
            sendCommand(rpc::CMD_ESP_UPDATE_FINISH);
            m_espUpdateState = EspUpdateState::Idle;
            m_espUpdateData.clear();
            m_espUpdateStaleNack = true;  // M1 may still send a late NACK/ACK — absorb it
            resumeKeepaliveIfIdle();

            emit espUpdateError("Timeout waiting for device response during " + state +
                                ".\nClose qMonstatek, reboot the M1, then reopen qMonstatek and try again.");
        }
    });

    // File upload timeout
    m_fileUploadTimeout.setSingleShot(true);
    connect(&m_fileUploadTimeout, &QTimer::timeout, this, [this]() {
        if (m_fileUploadState == FileUploadState::Idle)
            return;

        /* A lost WRITE_START ACK is safe to retry: firmware restarts that
         * transfer atomically. A lost data ACK is also safe on current M1OS,
         * which recognises the exact last chunk as an idempotent replay. */
        if (isConnected() && m_fileUploadState == FileUploadState::WaitingStartAck
            && m_fileUploadStartAttempts < 3) {
            qWarning() << "File upload: START ACK timeout; retrying"
                       << "attempt" << (m_fileUploadStartAttempts + 1);
            fileUploadSendStart();
            return;
        }
        if (isConnected() && m_fileUploadState == FileUploadState::SendingData
            && !m_fileUploadInflightChunk.isEmpty() && m_fileUploadChunkAttempts < 3) {
            qWarning() << "File upload: DATA ACK timeout; replaying chunk"
                       << "attempt" << (m_fileUploadChunkAttempts + 1);
            fileUploadResendChunk();
            return;
        }

        qWarning() << "File upload timeout";
        resetFileUploadTransferState();
        m_uploadQueue.clear();
        m_uploadQueueIndex = -1;
        m_mkdirQueue.clear();
        m_mkdirQueueIndex = -1;
        resumeKeepaliveIfIdle();
        emit fileOperationError("Upload timed out waiting for device response");
    });

    // FILE_READ has no explicit end-of-file frame: the final data frame is
    // shorter than the firmware's 1024-byte read block.  A timeout prevents a
    // lost frame from leaving a view permanently in its loading state.
    m_fileDownloadTimeout.setSingleShot(true);
    connect(&m_fileDownloadTimeout, &QTimer::timeout, this, [this]() {
        if (!m_fileDownloadActive)
            return;
        m_fileDownloadBuf.clear();
        m_fileDownloadDest.clear();
        m_fileDownloadActive = false;
        qWarning() << "FILE_READ timed out";
        emit fileOperationError("Timed out waiting for file data");
    });

    // APP_LIST reads the M1OS app-index snapshot. Never leave its pending flag
    // latched forever if the device resets or a reply is lost; otherwise every
    // later Catalog/Menu Layout load is silently ignored.
    m_appListTimeout.setSingleShot(true);
    connect(&m_appListTimeout, &QTimer::timeout, this, [this]() {
        if (!m_appListPending)
            return;
        /* M1OS before the versioned catalog command may silently ignore it.
         * Fall back once to the original list so Studio remains useful with
         * every existing M1OS release. */
        if (m_appListUsingExtended) {
            qDebug() << "APP_LIST_EXT timed out; falling back to legacy APP_LIST";
            m_appListUsingExtended = false;
            m_appListBusyRetries = 0;
            m_appListTimeout.start(8000);
            sendCommand(rpc::CMD_APP_LIST, QByteArray());
            return;
        }
        m_appListPending = false;
        qWarning() << "APP_LIST timed out";
        emit appListError("Timed out waiting for the installed-app list");
    });

    // M1OS returns BUSY rather than letting a Catalog request collide with an
    // in-progress app-index refresh. Keep the request pending and retry a few
    // times so the user never has to press a second button for normal contention.
    m_appListRetryTimer.setSingleShot(true);
    connect(&m_appListRetryTimer, &QTimer::timeout, this, [this]() {
        if (!m_appListPending || !isConnected())
            return;
        m_appListTimeout.start(8000);
        sendCommand(m_appListUsingExtended ? rpc::CMD_APP_LIST_EXT : rpc::CMD_APP_LIST,
                    QByteArray());
    });

    // Start device scanning
    m_discovery.startScanning();
}

M1Device::~M1Device()
{
    // The transports close (and signal it) as they are destroyed, after members
    // the slots use, such as m_deviceInfo, are already gone.
    m_serialTransport.disconnect(this);
    if (m_wifiTransport)
        m_wifiTransport->disconnect(this);
}

/* ──────────── Connection ──────────── */

bool M1Device::connectToDevice(const QString &portName)
{
    // Ensure serial transport is active
    if (m_transport != &m_serialTransport)
        setTransport(&m_serialTransport);

    if (!m_transport->open(portName)) {
        return false;
    }

    m_serialReconnectTimer.stop();
    m_serialReconnectPort.clear();
    m_serialReconnectAttempts = 0;
    startSession();
    return true;
}

bool M1Device::connectToDeviceWifi(const QString &hostPort)
{
    // A user-selected WiFi connection supersedes any pending USB recovery.
    m_serialReconnectTimer.stop();
    m_serialReconnectPort.clear();
    m_serialReconnectAttempts = 0;

    // Create the threaded WiFi transport (or reuse existing)
    if (!m_wifiTransport) {
        m_wifiTransport = new WifiTransport(this);
    }
    setTransport(m_wifiTransport);

    // Wire the WiFi-specific channels (control frames, decoded screen frames,
    // inbound-activity liveness ticks). setTransport() has just cleared any
    // previous connections from this transport to us, so UniqueConnection keeps
    // things idempotent across reconnects.
    connect(m_wifiTransport, &WifiTransport::controlFrame,
            this, &M1Device::onFrameReceived, Qt::UniqueConnection);
    connect(m_wifiTransport, &WifiTransport::screenFrame,
            this, &M1Device::onWifiScreenFrame, Qt::UniqueConnection);
    connect(m_wifiTransport, &WifiTransport::inboundActivity,
            this, &M1Device::onInboundActivity, Qt::UniqueConnection);

    m_wifiTarget = hostPort;
    m_userDisconnecting = false;
    m_pendingSessionStart = true;

    // Non-blocking open: the connection result arrives via onTransportConnected().
    if (!m_transport->open(hostPort)) {
        setTransport(&m_serialTransport);
        m_pendingSessionStart = false;
        return false;
    }
    // startSession() runs once the socket reports connected (async).
    return true;
}

void M1Device::disconnect()
{
    m_keepaliveSuspended = false;
    m_pingTimer.stop();
    m_wifiReconnectTimer.stop();
    m_serialReconnectTimer.stop();
    m_serialReconnectPort.clear();
    m_serialReconnectAttempts = 0;
    m_wifiWasConnected = false;
    m_wifiReconnectAttempts = 0;
    if (m_screenStreaming) {
        stopScreenStream();
    }
    m_userDisconnecting = true;
    m_transport->close();
    m_codec.reset();
}

bool M1Device::isConnected() const
{
    return m_transport && m_transport->isConnected();
}

QString M1Device::portName() const
{
    return m_transport ? m_transport->targetName() : QString();
}

QString M1Device::connectionType() const
{
    return m_transport ? m_transport->transportName() : QStringLiteral("None");
}

void M1Device::setLogToFile(bool enabled)
{
    if (enabled == m_logToFile)
        return;
    m_logToFile = enabled;

    if (enabled) {
        m_logFile.setFileName(m_logFilePath);
        if (m_logFile.open(QIODevice::WriteOnly | QIODevice::Append
                           | QIODevice::Unbuffered)) {
            const QByteArray hdr =
                QStringLiteral("\n===== session %1 =====\n")
                    .arg(QDateTime::currentDateTime().toString(Qt::ISODate))
                    .toUtf8();
            m_logFile.write(hdr);
            m_logFile.flush();
        } else {
            qWarning() << "Log-to-file: cannot open" << m_logFilePath
                       << ":" << m_logFile.errorString();
            m_logToFile = false;   // couldn't open — stay off
            emit errorOccurred(QStringLiteral("Cannot open log file: ")
                               + m_logFile.errorString());
        }
    } else if (m_logFile.isOpen()) {
        m_logFile.flush();
        m_logFile.close();
    }

    QSettings().setValue(QStringLiteral("logging/enabled"), m_logToFile);
    emit logToFileChanged(m_logToFile);
}

void M1Device::setLogFilePath(const QString &path)
{
    // Accept a plain path or a file:// URL (from a QML FileDialog).
    QString local = path.startsWith(QStringLiteral("file:"))
                        ? QUrl(path).toLocalFile()
                        : path;
    if (local.isEmpty() || local == m_logFilePath)
        return;
    m_logFilePath = local;
    QSettings().setValue(QStringLiteral("logging/filePath"), m_logFilePath);

    // If we're actively logging, reopen at the new location.
    if (m_logToFile) {
        setLogToFile(false);
        setLogToFile(true);
    }
    emit logFilePathChanged(m_logFilePath);
}

void M1Device::setDeviceLogVerbose(bool on)
{
    m_deviceLogVerbose = on;
    QSettings().setValue(QStringLiteral("logging/deviceVerbose"), on);

    // Keep the USB control link free of diagnostic traffic unless the user has
    // explicitly enabled a capture. INFO = 3; NONE = 0.
    if (isConnected()) {
        QByteArray p(1, static_cast<char>(on ? 3 : 0));
        sendCommand(rpc::CMD_SET_LOG_LEVEL, p);
    }
    emit deviceLogVerboseChanged(on);
}

void M1Device::setTransport(AbstractTransport *transport)
{
    // Disconnect old transport signals
    if (m_transport) {
        QObject::disconnect(m_transport, nullptr, this, nullptr);
    }

    m_transport = transport;

    // Wire new transport signals
    connect(m_transport, &AbstractTransport::dataReceived,
            this, &M1Device::onTransportData);
    connect(m_transport, &AbstractTransport::connectionChanged,
            this, &M1Device::onTransportConnected);
    connect(m_transport, &AbstractTransport::errorOccurred,
            this, &M1Device::errorOccurred);
}

void M1Device::startSession()
{
    m_codec.reset();
    m_keepaliveSuspended = false;
    m_missedPongs = 0;
    m_lastInboundMs = QDateTime::currentMSecsSinceEpoch();
    // Fresh CRC-dialect handshake: assume correct until a validated reply proves
    // otherwise. The ping loop probes the legacy dialect if this device is old.
    rpc::resetCrcDialect();
    m_dialectResolved = false;
    sendCommand(rpc::CMD_PING);
    // Explicitly reassert the normal quiet level after every reconnect. This
    // prevents buffered diagnostic frames from competing with file/flash ACKs
    // after a Windows USB idle/resume. INFO is opt-in in Debug Terminal.
    QByteArray logLevel(1, static_cast<char>(m_deviceLogVerbose ? 3 : 0));
    sendCommand(rpc::CMD_SET_LOG_LEVEL, logLevel);
    QTimer::singleShot(100, this, &M1Device::requestDeviceInfo);
    m_pingTimer.start(3000);
}

void M1Device::suspendKeepalive()
{
    if (m_keepaliveSuspended)
        return;

    m_keepaliveSuspended = true;
    m_pingTimer.stop();
}

void M1Device::resumeKeepaliveIfIdle()
{
    if (!m_keepaliveSuspended)
        return;

    if (m_fileUploadState != FileUploadState::Idle
        || m_fwUpdateState != FwUpdateState::Idle
        || m_espUpdateState != EspUpdateState::Idle
        || m_bankErasePending) {
        return;
    }

    m_keepaliveSuspended = false;
    if (isConnected())
        m_pingTimer.start(3000);
}

/* ──────────── Device Info ──────────── */

void M1Device::requestDeviceInfo()
{
    sendCommand(rpc::CMD_GET_DEVICE_INFO);
}

/* ──────────── Screen Mirror ──────────── */

void M1Device::startScreenStream(int fps)
{
    if (fps < 1) fps = 1;
    if (fps > 15) fps = 15;

    // Screen now travels over a dedicated UDP channel (COMMS_REBUILD_SPEC §2),
    // decoupled from the control link — the old WiFi FPS cap is no longer needed.
    QByteArray payload;
    payload.append(static_cast<char>(fps));

    // WiFi: extend SCREEN_START to [fps:u8][udp_port:u16 LE] and arm the UDP
    // receiver (resets the epoch/frame_seq latch for a fresh stream).
    if (m_wifiTransport && m_transport == m_wifiTransport) {
        const quint16 port = m_wifiTransport->udpScreenPort();
        payload.append(static_cast<char>(port & 0xFF));
        payload.append(static_cast<char>((port >> 8) & 0xFF));
        m_wifiTransport->armScreen();
    }

    sendCommand(rpc::CMD_SCREEN_START, payload);
    m_screenStreaming = true;
    m_screenWanted    = true;    // remember intent so a WiFi reconnect re-arms the UDP stream
    m_screenFps       = fps;
    emit screenStreamingChanged(true);
}

void M1Device::stopScreenStream()
{
    if (m_wifiTransport && m_transport == m_wifiTransport)
        m_wifiTransport->disarmScreen();
    sendCommand(rpc::CMD_SCREEN_STOP);
    m_screenStreaming = false;
    m_screenWanted    = false;   // user stopped it — don't re-arm on future reconnects
    emit screenStreamingChanged(false);
}

void M1Device::captureScreen()
{
    sendCommand(rpc::CMD_SCREEN_CAPTURE);
}

bool M1Device::saveScreenshot(const QString &filePath)
{
    if (m_lastScreenImage.isNull())
        return false;
    return m_lastScreenImage.save(filePath, "PNG");
}

/* ──────────── Remote Control ──────────── */

void M1Device::buttonPress(int buttonId)
{
    QByteArray payload;
    payload.append(static_cast<char>(buttonId & 0xFF));
    sendCommand(rpc::CMD_BUTTON_PRESS, payload);
}

void M1Device::buttonRelease(int buttonId)
{
    QByteArray payload;
    payload.append(static_cast<char>(buttonId & 0xFF));
    sendCommand(rpc::CMD_BUTTON_RELEASE, payload);
}

void M1Device::buttonClick(int buttonId)
{
    qDebug() << "buttonClick(" << buttonId << ")";
    QByteArray payload;
    payload.append(static_cast<char>(buttonId & 0xFF));
    sendCommand(rpc::CMD_BUTTON_CLICK, payload);
}

/* ──────────── Debug / CLI Terminal ──────────── */

void M1Device::sendCliCommand(const QString &command)
{
    qDebug() << "CLI exec:" << command;
    QByteArray payload = command.toUtf8();
    payload.append('\0');
    sendCommand(rpc::CMD_CLI_EXEC, payload);
}

void M1Device::sendEspUartSnoop()
{
    qDebug() << "ESP UART snoop: requesting boot capture";
    sendCommand(rpc::CMD_ESP_UART_SNOOP);
}

/* ──────────── File Operations ──────────── */

void M1Device::requestFileList(const QString &path)
{
    QByteArray payload = path.toUtf8();
    payload.append('\0');  // null-terminate
    sendCommand(rpc::CMD_FILE_LIST, payload);
}

void M1Device::requestAppList()
{
    if (m_appListPending) {
        qDebug() << "APP_LIST already in progress; retaining the existing request";
        return;
    }

    // The versioned response starts with M1OS 1.1.37. Older firmware silently
    // ignores an unknown deferred command, so probing first needlessly leaves
    // Studio waiting for eight seconds before it can use the legacy command.
    const bool supportsVersionedList =
        (m_deviceInfo.fwMajor > 1) ||
        (m_deviceInfo.fwMajor == 1 && m_deviceInfo.fwMinor > 1) ||
        (m_deviceInfo.fwMajor == 1 && m_deviceInfo.fwMinor == 1 &&
          m_deviceInfo.fwBuild >= 37);
    m_appListPending = true;
    m_appListUsingExtended = supportsVersionedList;
    m_appListBusyRetries = 0;
    m_appListTimeout.start(8000);
    sendCommand(supportsVersionedList ? rpc::CMD_APP_LIST_EXT : rpc::CMD_APP_LIST,
                QByteArray());
}

void M1Device::requestMenuList()
{
    // Fire-and-forget: firmware older than 1.1.46 ignores the unknown command,
    // and the editor simply falls back to showing apps only.
    sendCommand(rpc::CMD_MENU_LIST, QByteArray());
}

void M1Device::writeMenuConfig(const QString &content)
{
    // Stage the generated menu.cfg to a temp file, then upload it whole to
    // 0:/System/menu.cfg (self-healing rewrite; the firmware creates 0:/System if
    // it does not exist). menuConfigSaved() fires on completion.
    const QString tmp = QDir::tempPath() + "/m1_menu_cfg.txt";
    QFile f(tmp);
    if (!f.open(QIODevice::WriteOnly | QIODevice::Truncate)) {
        emit fileOperationError("Cannot stage menu.cfg locally: " + tmp);
        return;
    }
    f.write(content.toUtf8());
    f.close();

    m_menuCfgUploading = true;
    uploadFile(tmp, "0:/System/menu.cfg");
}

void M1Device::downloadFile(const QString &remotePath, const QString &localPath)
{
    if (m_fileDownloadActive) {
        emit fileOperationError("Download already in progress");
        return;
    }

    m_fileDownloadBuf.clear();
    m_fileDownloadDest = localPath;
    m_fileDownloadActive = true;
    m_fileDownloadTimeout.start(10000);

    QByteArray payload = remotePath.toUtf8();
    payload.append('\0');
    sendCommand(rpc::CMD_FILE_READ, payload);
}

void M1Device::uploadFile(const QString &localPath, const QString &remotePath)
{
    if (m_fileUploadState != FileUploadState::Idle) {
        emit fileOperationError("Upload already in progress");
        return;
    }
    if (m_fwUpdateState != FwUpdateState::Idle
        || m_espUpdateState != EspUpdateState::Idle
        || m_bankErasePending) {
        emit fileOperationError("Cannot upload while a firmware operation is in progress");
        return;
    }

    QFile file(localPath);
    if (!file.open(QIODevice::ReadOnly)) {
        emit fileOperationError("Cannot open local file: " + localPath);
        return;
    }

    m_fileUploadData = file.readAll();
    file.close();

    m_fileUploadSize = static_cast<uint32_t>(m_fileUploadData.size());
    m_fileUploadOffset = 0;

    if (m_fileUploadSize == 0) {
        emit fileOperationError("File is empty");
        m_fileUploadData.clear();
        return;
    }

    // Send WRITE_START: size(4 LE) + path
    QByteArray payload;
    payload.append(static_cast<char>(m_fileUploadSize & 0xFF));
    payload.append(static_cast<char>((m_fileUploadSize >> 8) & 0xFF));
    payload.append(static_cast<char>((m_fileUploadSize >> 16) & 0xFF));
    payload.append(static_cast<char>((m_fileUploadSize >> 24) & 0xFF));
    payload.append(remotePath.toUtf8());
    payload.append('\0');

    m_fileUploadStartPayload = payload;
    m_fileUploadState = FileUploadState::WaitingStartAck;
    m_fileUploadStartAttempts = 0;
    m_fileUploadChunkAttempts = 0;
    m_fileUploadInflightChunk.clear();
    suspendKeepalive();
    fileUploadSendStart();

    qDebug() << "File upload: starting, size =" << m_fileUploadSize
             << "bytes, remote =" << remotePath;
}

void M1Device::fileUploadSendStart()
{
    ++m_fileUploadStartAttempts;
    m_fileUploadPendingSeq = sendCommand(rpc::CMD_FILE_WRITE_START,
                                          m_fileUploadStartPayload);
    // The M1 must first acquire and validate the SD card.  Keep this above the
    // firmware's bounded SD-status window so qM does not manufacture a retry
    // storm while that check is still in progress.
    m_fileUploadTimeout.start(10000);
}

void M1Device::fileUploadSendNextChunk()
{
    if (m_fileUploadOffset >= m_fileUploadSize) {
        // All data sent — send FINISH
        m_fileUploadState = FileUploadState::WaitingFinishAck;
        m_fileUploadTimeout.start(10000);
        m_fileUploadPendingSeq = sendCommand(rpc::CMD_FILE_WRITE_FINISH);
        return;
    }

    constexpr int CHUNK_SIZE = 512;
    int chunkLen = qMin(CHUNK_SIZE,
                        static_cast<int>(m_fileUploadSize - m_fileUploadOffset));

    m_fileUploadInflightChunk.clear();
    m_fileUploadInflightChunk.append(static_cast<char>(m_fileUploadOffset & 0xFF));
    m_fileUploadInflightChunk.append(static_cast<char>((m_fileUploadOffset >> 8) & 0xFF));
    m_fileUploadInflightChunk.append(static_cast<char>((m_fileUploadOffset >> 16) & 0xFF));
    m_fileUploadInflightChunk.append(static_cast<char>((m_fileUploadOffset >> 24) & 0xFF));
    m_fileUploadInflightChunk.append(m_fileUploadData.mid(
        static_cast<int>(m_fileUploadOffset), chunkLen));

    m_fileUploadChunkAttempts = 1;
    m_fileUploadPendingSeq = sendCommand(rpc::CMD_FILE_WRITE_DATA,
                                          m_fileUploadInflightChunk);
    m_fileUploadTimeout.start(2500);

    m_fileUploadOffset += chunkLen;
    int pct = static_cast<int>(m_fileUploadOffset * 100 / m_fileUploadSize);
    emit fileUploadProgress(pct);
}

void M1Device::fileUploadResendChunk()
{
    ++m_fileUploadChunkAttempts;
    m_fileUploadPendingSeq = sendCommand(rpc::CMD_FILE_WRITE_DATA,
                                          m_fileUploadInflightChunk);
    m_fileUploadTimeout.start(2500);
}

void M1Device::resetFileUploadTransferState()
{
    m_fileUploadTimeout.stop();
    m_fileUploadState = FileUploadState::Idle;
    m_fileUploadData.clear();
    m_fileUploadStartPayload.clear();
    m_fileUploadInflightChunk.clear();
    m_fileUploadOffset = 0;
    m_fileUploadSize = 0;
    m_fileUploadPendingSeq = 0;
    m_fileUploadStartAttempts = 0;
    m_fileUploadChunkAttempts = 0;
}

void M1Device::deleteFile(const QString &remotePath)
{
    m_pendingFileCmd = rpc::CMD_FILE_DELETE;
    QByteArray payload = remotePath.toUtf8();
    payload.append('\0');
    sendCommand(rpc::CMD_FILE_DELETE, payload);
}

void M1Device::deleteTree(const QString &remotePath)
{
    m_pendingFileCmd = rpc::CMD_FILE_DELETE_TREE;
    QByteArray payload = remotePath.toUtf8();
    payload.append('\0');
    sendCommand(rpc::CMD_FILE_DELETE_TREE, payload);
}

void M1Device::renameFile(const QString &oldPath, const QString &newPath)
{
    m_pendingFileCmd = rpc::CMD_FILE_RENAME;
    QByteArray payload = oldPath.toUtf8();
    payload.append('\0');                 // separator between old and new path
    payload.append(newPath.toUtf8());
    sendCommand(rpc::CMD_FILE_RENAME, payload);
}

void M1Device::makeDirectory(const QString &remotePath)
{
    m_pendingFileCmd = rpc::CMD_FILE_MKDIR;
    QByteArray payload = remotePath.toUtf8();
    payload.append('\0');
    sendCommand(rpc::CMD_FILE_MKDIR, payload);
}

/* ──────────── Multi-File / Folder Upload ──────────── */

void M1Device::uploadFiles(const QVariantList &fileUrls, const QString &remotePath)
{
    if (m_uploadQueueIndex >= 0 || m_fileUploadState != FileUploadState::Idle) {
        emit fileOperationError("Upload already in progress");
        return;
    }

    m_uploadQueue.clear();
    m_mkdirQueue.clear();
    m_mkdirQueueIndex = -1;

    for (const QVariant &v : fileUrls) {
        QString localPath = QUrl(v.toString()).toLocalFile();
        if (localPath.isEmpty()) localPath = v.toString();
        QString fileName = QFileInfo(localPath).fileName();
        QString rp = remotePath;
        if (!rp.endsWith("/")) rp += "/";
        m_uploadQueue.append({localPath, rp + fileName});
    }

    if (m_uploadQueue.isEmpty()) {
        emit fileOperationError("No files selected");
        return;
    }

    qDebug() << "Multi-upload: queued" << m_uploadQueue.size() << "files";
    startUploadQueue();
}

void M1Device::uploadFolder(const QString &localFolderUrl, const QString &remotePath)
{
    if (m_uploadQueueIndex >= 0 || m_fileUploadState != FileUploadState::Idle) {
        emit fileOperationError("Upload already in progress");
        return;
    }

    QString localFolder = QUrl(localFolderUrl).toLocalFile();
    if (localFolder.isEmpty()) localFolder = localFolderUrl;

    QDir baseDir(localFolder);
    if (!baseDir.exists()) {
        emit fileOperationError("Local folder not found: " + localFolder);
        return;
    }

    QString baseName = baseDir.dirName();
    QString remoteBase = remotePath;
    if (!remoteBase.endsWith("/")) remoteBase += "/";
    remoteBase += baseName;

    QStringList dirs;
    QList<UploadQueueItem> files;

    dirs.append(remoteBase);

    QDirIterator it(localFolder, QDir::Files | QDir::Dirs | QDir::NoDotAndDotDot,
                    QDirIterator::Subdirectories);
    while (it.hasNext()) {
        it.next();
        QString relPath = baseDir.relativeFilePath(it.filePath());
        QString remoteFull = remoteBase + "/" + relPath.replace("\\", "/");

        if (it.fileInfo().isDir()) {
            dirs.append(remoteFull);
        } else {
            files.append({it.filePath(), remoteFull});
        }
    }

    // Sort dirs by path length so parents are created before children
    std::sort(dirs.begin(), dirs.end(), [](const QString &a, const QString &b) {
        return a.length() < b.length();
    });

    m_uploadQueue = files;
    m_mkdirQueue = dirs;

    if (dirs.isEmpty() && files.isEmpty()) {
        emit fileOperationError("Folder is empty");
        return;
    }

    qDebug() << "Folder upload:" << dirs.size() << "dirs," << files.size() << "files";

    // Start creating directories first
    if (!dirs.isEmpty()) {
        m_mkdirQueueIndex = 0;
        emit multiUploadProgress(0, files.size(), "Creating directories...");
        m_pendingFileCmd = rpc::CMD_FILE_MKDIR;
        QByteArray payload = dirs[0].toUtf8();
        payload.append('\0');
        sendCommand(rpc::CMD_FILE_MKDIR, payload);
    } else {
        startUploadQueue();
    }
}

void M1Device::startUploadQueue()
{
    if (m_uploadQueue.isEmpty()) {
        emit multiUploadComplete(0);
        return;
    }
    m_uploadQueueIndex = 0;
    auto &item = m_uploadQueue[0];
    emit multiUploadProgress(1, m_uploadQueue.size(), QFileInfo(item.localPath).fileName());
    uploadFile(item.localPath, item.remotePath);
}

void M1Device::advanceUploadQueue()
{
    m_uploadQueueIndex++;
    if (m_uploadQueueIndex >= m_uploadQueue.size()) {
        int total = m_uploadQueue.size();
        m_uploadQueue.clear();
        m_uploadQueueIndex = -1;
        emit multiUploadComplete(total);
        return;
    }
    auto &item = m_uploadQueue[m_uploadQueueIndex];
    emit multiUploadProgress(m_uploadQueueIndex + 1, m_uploadQueue.size(),
                             QFileInfo(item.localPath).fileName());
    uploadFile(item.localPath, item.remotePath);
}

void M1Device::advanceMkdirQueue()
{
    m_mkdirQueueIndex++;
    if (m_mkdirQueueIndex >= m_mkdirQueue.size()) {
        m_mkdirQueue.clear();
        m_mkdirQueueIndex = -1;
        // All dirs created — start file uploads
        if (!m_uploadQueue.isEmpty()) {
            startUploadQueue();
        } else {
            emit multiUploadComplete(0);
        }
        return;
    }
    m_pendingFileCmd = rpc::CMD_FILE_MKDIR;
    QByteArray payload = m_mkdirQueue[m_mkdirQueueIndex].toUtf8();
    payload.append('\0');
    sendCommand(rpc::CMD_FILE_MKDIR, payload);
}

/* ──────────── SD Card Mount/Unmount ──────────── */

void M1Device::mountSdCard()
{
    m_pendingFileCmd = rpc::CMD_SD_MOUNT;
    sendCommand(rpc::CMD_SD_MOUNT);
}

void M1Device::unmountSdCard()
{
    m_pendingFileCmd = rpc::CMD_SD_UNMOUNT;
    sendCommand(rpc::CMD_SD_UNMOUNT);
}

/* ──────────── Firmware Update ──────────── */

void M1Device::requestFwInfo()
{
    sendCommand(rpc::CMD_FW_INFO);
}

void M1Device::startFwUpdate(const QString &binFilePath)
{
    if (m_fwUpdateState != FwUpdateState::Idle) {
        emit fwUpdateError("Firmware update already in progress");
        return;
    }
    if (m_fileUploadState != FileUploadState::Idle
        || m_espUpdateState != EspUpdateState::Idle
        || m_bankErasePending) {
        emit fwUpdateError("Cannot start an M1 update while another transfer is in progress");
        return;
    }

    QFile file(binFilePath);
    if (!file.open(QIODevice::ReadOnly)) {
        emit fwUpdateError("Cannot open firmware file: " + binFilePath);
        return;
    }

    m_fwUpdateData = file.readAll();
    file.close();

    m_fwUpdateSize = static_cast<uint32_t>(m_fwUpdateData.size());

    if (m_fwUpdateSize == 0 || m_fwUpdateSize % 4 != 0) {
        emit fwUpdateError("Invalid firmware file: size must be non-zero and 4-byte aligned");
        return;
    }

    if (m_fwUpdateSize > 0x100000) {  // 1MB max
        emit fwUpdateError("Firmware file too large (max 1MB)");
        return;
    }

    // Send FW_UPDATE_START: size(4) + crc32(4)
    // CRC-32 is 0 — firmware skips CRC check when 0
    uint32_t crc32 = 0;
    QByteArray payload;
    payload.append(reinterpret_cast<const char*>(&m_fwUpdateSize), 4);
    payload.append(reinterpret_cast<const char*>(&crc32), 4);

    m_fwUpdateOffset = 0;
    m_fwUpdateState = FwUpdateState::WaitingStartAck;
    suspendKeepalive();
    m_fwUpdateTimeout.start(15000);  // 15s for bank erase

    qDebug() << "FW update: starting, size =" << m_fwUpdateSize << "bytes";
    sendCommand(rpc::CMD_FW_UPDATE_START, payload);
    emit fwUpdateProgress(0);
}

void M1Device::fwUpdateSendNextChunk()
{
    constexpr int CHUNK_SIZE = 1024;

    if (m_fwUpdateOffset >= m_fwUpdateSize) {
        // All data sent, send FINISH
        qDebug() << "FW update: all chunks sent, sending FINISH";
        m_fwUpdateState = FwUpdateState::WaitingFinishAck;
        m_fwUpdateTimeout.start(15000);  // 15s for CRC verification
        sendCommand(rpc::CMD_FW_UPDATE_FINISH);
        return;
    }

    int chunkLen = qMin(CHUNK_SIZE,
                        static_cast<int>(m_fwUpdateSize - m_fwUpdateOffset));

    QByteArray chunkPayload;
    chunkPayload.append(reinterpret_cast<const char*>(&m_fwUpdateOffset), 4);
    chunkPayload.append(m_fwUpdateData.mid(
        static_cast<int>(m_fwUpdateOffset), chunkLen));

    sendCommand(rpc::CMD_FW_UPDATE_DATA, chunkPayload);

    m_fwUpdateOffset += chunkLen;
    int pct = static_cast<int>(m_fwUpdateOffset * 100 / m_fwUpdateSize);
    emit fwUpdateProgress(pct);
}

void M1Device::swapBanks()
{
    m_bankSwapPending = true;
    sendCommand(rpc::CMD_FW_BANK_SWAP);
}

void M1Device::eraseInactiveBank()
{
    if (m_fileUploadState != FileUploadState::Idle
        || m_fwUpdateState != FwUpdateState::Idle
        || m_espUpdateState != EspUpdateState::Idle
        || m_bankErasePending) {
        emit bankEraseError("Cannot erase a bank while another transfer is in progress");
        return;
    }
    m_bankErasePending = true;
    suspendKeepalive();  // Erase takes ~5s; keep the RPC stream exclusive.
    sendCommand(rpc::CMD_FW_BANK_ERASE);
}

void M1Device::enterDfu()
{
    sendCommand(rpc::CMD_FW_DFU_ENTER);
}

void M1Device::reboot()
{
    sendCommand(rpc::CMD_REBOOT);
    // Proactively close so auto-reconnect does a clean full reinit.
    // Without this, a fast reboot may not trigger a serial ResourceError,
    // leaving stale state (no fresh deviceInfo, locked update paths).
    QTimer::singleShot(500, this, [this]() {
        if (isConnected()) {
            qInfo() << "Reboot: closing connection for clean reconnect";
            m_transport->close();
        }
    });
}

void M1Device::shutdown()
{
    sendCommand(rpc::CMD_POWER_OFF);
}

/* ──────────── ESP32 Update ──────────── */

void M1Device::requestEspInfo()
{
    sendCommand(rpc::CMD_ESP_INFO);
}

void M1Device::initEsp32()
{
    sendCliCommand("mtest 70 0");
    // Refresh device info after delay to pick up esp32Ready status
    QTimer::singleShot(2000, this, &M1Device::requestDeviceInfo);
}

void M1Device::rebootEsp32()
{
    // ESP-only reboot (mtest 78 -> m1_esp32_reboot on the M1): cold-resets the
    // ESP without rebooting the M1. Refresh device info after it boots + relinks.
    sendCliCommand("mtest 78 0");
    QTimer::singleShot(2500, this, &M1Device::requestDeviceInfo);
}

QVariantMap M1Device::inspectEspImage(const QString &binFilePath) const
{
    QFile file(binFilePath);
    if (!file.open(QIODevice::ReadOnly)) {
        return {
            { QStringLiteral("type"), QStringLiteral("unknown") },
            { QStringLiteral("valid"), false },
            { QStringLiteral("recommendedFlashAddr"), -1 },
            { QStringLiteral("detail"), QStringLiteral("Cannot open ESP32 firmware file: ") + binFilePath }
        };
    }

    const qint64 size = file.size();
    // Only the ESP header and the partition-table marker are needed to decide
    // factory vs app-only.  Do not load a multi-megabyte image just to update
    // the picker in QML.
    const QByteArray prefix = file.read(ESP_PARTITION_TABLE_OFFSET + ESP_PARTITION_TABLE_MARKER_SIZE);
    return toVariantMap(inspectEspImageBytes(prefix, size));
}

void M1Device::startEspUpdate(const QString &binFilePath, uint32_t flashAddr, bool force)
{
    if (m_espUpdateState != EspUpdateState::Idle) {
        emit espUpdateError("ESP32 update already in progress");
        return;
    }
    if (m_fileUploadState != FileUploadState::Idle
        || m_fwUpdateState != FwUpdateState::Idle
        || m_bankErasePending) {
        emit espUpdateError("Cannot start an ESP32 update while another transfer is in progress");
        return;
    }

    QFile file(binFilePath);
    if (!file.open(QIODevice::ReadOnly)) {
        emit espUpdateError("Cannot open ESP32 firmware file: " + binFilePath);
        return;
    }

    m_espUpdateData = file.readAll();
    file.close();

    m_espUpdateSize = static_cast<uint32_t>(m_espUpdateData.size());
    m_espUpdateFlashAddr = flashAddr;

    if (m_espUpdateSize == 0) {
        emit espUpdateError("Firmware file is empty");
        m_espUpdateData.clear();
        return;
    }

    // Repeat the file-picker's local validation immediately before creating an
    // ESP update request.  This catches a replaced file or a direct caller and
    // exits before any serial traffic, erase, or M1 state change.
    if (!force) {
        const EspImageInspection inspection = inspectEspImageBytes(m_espUpdateData, m_espUpdateSize);
        QString rejection;
        if (!inspection.valid) {
            rejection = inspection.detail;
        } else if (inspection.recommendedFlashAddr != static_cast<int>(flashAddr)) {
            rejection = inspection.detail + QStringLiteral(" qMonstatek changed no device state; select the matching image type.");
        }

        if (!rejection.isEmpty()) {
            m_espUpdateData.clear();
            // Let the manual pane treat this as a local correction, while older
            // update flows still receive their normal failure signal instead of
            // remaining in a busy state.
            emit espUpdatePreflightError(rejection, inspection.recommendedFlashAddr);
            emit espUpdateError(rejection);
            return;
        }
    }

    // Send ESP_UPDATE_START: size(4) + addr(4)
    QByteArray payload;
    payload.append(reinterpret_cast<const char*>(&m_espUpdateSize), 4);
    payload.append(reinterpret_cast<const char*>(&m_espUpdateFlashAddr), 4);

    m_espUpdateOffset = 0;
    m_espUpdateState = EspUpdateState::WaitingStartAck;
    suspendKeepalive();
    m_espUpdateTimeout.start(120000);  // 120s — 4MB factory erase can take 60-80s on ESP32

    // Log file MD5 for correlation with M1's local hash — verifies USB transfer integrity
    QByteArray fileMd5 = QCryptographicHash::hash(m_espUpdateData, QCryptographicHash::Md5).toHex();
    qDebug() << "ESP32 update: starting, size =" << m_espUpdateSize
             << "bytes, addr = 0x" << Qt::hex << flashAddr
             << "file MD5 =" << fileMd5;
    sendCommand(rpc::CMD_ESP_UPDATE_START, payload);
    emit espUpdateProgress(0);
    emit espUpdateStatus("Connecting to ESP32 and erasing flash — this can take up to 2 minutes. Please wait…");
}

void M1Device::espUpdateSendNextChunk()
{
    constexpr int CHUNK_SIZE = 1024;

    if (m_espUpdateOffset >= m_espUpdateSize) {
        qDebug() << "ESP32 update: all chunks sent, sending FINISH";
        m_espUpdateState = EspUpdateState::WaitingFinishAck;
        // MD5 verify reads entire flash region — scale timeout with image size
        // ~30s/MB for MD5 computation + 10s buffer
        int finishTimeout = static_cast<int>(m_espUpdateSize / (1024.0 * 1024.0) * 30000) + 10000;
        m_espUpdateTimeout.start(finishTimeout);
        emit espUpdateStatus("Verifying flash (MD5)...");
        sendCommand(rpc::CMD_ESP_UPDATE_FINISH);
        return;
    }

    int chunkLen = qMin(CHUNK_SIZE,
                        static_cast<int>(m_espUpdateSize - m_espUpdateOffset));

    QByteArray chunkPayload;
    chunkPayload.append(reinterpret_cast<const char*>(&m_espUpdateOffset), 4);
    chunkPayload.append(m_espUpdateData.mid(
        static_cast<int>(m_espUpdateOffset), chunkLen));

    sendCommand(rpc::CMD_ESP_UPDATE_DATA, chunkPayload);

    m_espUpdateOffset += chunkLen;
    int pct = static_cast<int>(m_espUpdateOffset * 100 / m_espUpdateSize);
    emit espUpdateProgress(pct);
}

/* ──────────── Internal ──────────── */

uint8_t M1Device::sendCommand(uint8_t cmd, const QByteArray &payload)
{
    uint8_t seq = m_codec.nextSeq();
    QByteArray frame = rpc::FrameCodec::buildFrame(cmd, seq, payload);
    m_transport->send(frame);
    return seq;
}

void M1Device::onTransportData(const QByteArray &data)
{
    m_codec.feed(data);
}

void M1Device::onFrameReceived(rpc::Frame frame)
{
    // Any complete inbound frame counts as link liveness (§3).
    m_lastInboundMs = QDateTime::currentMSecsSinceEpoch();

    // First validated frame latches the device's CRC dialect (see crc16.*).
    // Surface legacy/compat mode once, and re-request device info in case the
    // initial request went out under the wrong dialect and was dropped.
    if (!m_dialectResolved && rpc::crcDialectLocked()) {
        m_dialectResolved = true;
        m_legacyCompatMode = (rpc::txCrcDialect() == rpc::CrcDialect::Legacy);
        if (m_legacyCompatMode) {
            qWarning() << "CRC compat: device uses the LEGACY (pre-fix) CRC — old "
                          "firmware. Compatibility mode enabled; update recommended.";
            emit legacyFirmwareDetected();
        }
        emit legacyCompatModeChanged(m_legacyCompatMode);
        requestDeviceInfo();
    }

    switch (frame.cmd) {
    case rpc::CMD_PONG: {
        m_missedPongs = 0;
        qint64 now = QDateTime::currentMSecsSinceEpoch();
        int latency = static_cast<int>(now - m_lastPingTime);
        emit pongReceived(latency);
        break;
    }
    case rpc::CMD_DEVICE_INFO_RESP:
        handleDeviceInfoResp(frame);
        break;
    case rpc::CMD_SCREEN_FRAME:
        handleScreenFrame(frame);
        break;
    case rpc::CMD_FW_INFO_RESP:
        handleFwInfoResp(frame);
        break;
    case rpc::CMD_FILE_LIST_RESP:
        handleFileListResp(frame);
        break;
    case rpc::CMD_FILE_READ_DATA:
        handleFileReadData(frame);
        break;
    case rpc::CMD_APP_LIST:
        handleAppListResp(frame, false);
        break;
    case rpc::CMD_APP_LIST_EXT:
        handleAppListResp(frame, true);
        break;
    case rpc::CMD_MENU_LIST:
        handleMenuListResp(frame);
        break;
    case rpc::CMD_ACK:
        handleAck(frame);
        break;
    case rpc::CMD_NACK:
        handleNack(frame);
        break;
    case rpc::CMD_ESP_INFO_RESP:
        if (frame.payload.size() > 0) {
            QString ver = QString::fromUtf8(frame.payload);
            emit espInfoReceived(ver);
        }
        break;
    case rpc::CMD_CLI_RESP:
        if (frame.payload.size() > 0) {
            QString resp = QString::fromUtf8(frame.payload.constData(),
                                             frame.payload.size());
            emit cliResponseReceived(resp);
        }
        break;
    case rpc::CMD_ESP_UART_SNOOP_RESP: {
        int sz = frame.payload.size();
        qDebug() << "ESP UART snoop: received" << sz << "bytes";

        // Build both text and hex dump views
        QString text;
        // Printable text (replace non-printable with '.')
        QString printable;
        for (int i = 0; i < sz; i++) {
            char c = frame.payload.at(i);
            if (c == '\n' || c == '\r')
                printable += c;
            else if (c >= 0x20 && c < 0x7F)
                printable += c;
            else
                printable += '.';
        }

        // Full hex dump
        QString hexDump;
        for (int i = 0; i < sz; i++) {
            if (i > 0 && i % 16 == 0)
                hexDump += '\n';
            else if (i > 0)
                hexDump += ' ';
            hexDump += QString("%1").arg(
                static_cast<uint8_t>(frame.payload.at(i)), 2, 16, QChar('0'));
        }

        text = printable + "\n\n--- HEX DUMP ---\n" + hexDump;
        emit espUartSnoopReceived(text);
        break;
    }
    case rpc::CMD_LOG_MESSAGE:
        if (frame.payload.size() > 0) {
            // Optional crash-proof capture: when the user has enabled log-to-file,
            // append the RAW log bytes and flush to the OS immediately. Writing raw
            // (not just completed lines) means a fast M1 crash can't lose the final
            // partial line — usually the one that names the fault. OFF by default so
            // it doesn't grow an unbounded file every session (see setLogToFile).
            if (m_logToFile && m_logFile.isOpen()) {
                m_logFile.write(frame.payload);
                m_logFile.flush();
            }
            m_m1LogBuf.append(frame.payload);
            int start = 0;
            for (int i = 0; i < m_m1LogBuf.size(); ++i) {
                if (m_m1LogBuf.at(i) == '\n') {
                    QByteArray lineBytes = m_m1LogBuf.mid(start, i - start);
                    if (lineBytes.endsWith('\r'))
                        lineBytes.chop(1);
                    if (!lineBytes.isEmpty())
                        emit m1LogReceived(QString::fromUtf8(lineBytes));
                    start = i + 1;
                }
            }
            m_m1LogBuf = m_m1LogBuf.mid(start);
        }
        break;
    default:
        qDebug() << "Unhandled RPC command:" << Qt::hex << frame.cmd;
        break;
    }
}

void M1Device::handleDeviceInfoResp(const rpc::Frame &frame)
{
    if (frame.payload.size() < rpc::DEVICE_INFO_BASE_SIZE) {
        qWarning() << "Device info response too short:"
                   << frame.payload.size() << "bytes (need"
                   << rpc::DEVICE_INFO_BASE_SIZE << ")";
        return;
    }

    const auto *info = reinterpret_cast<const rpc::DeviceInfoPayload*>(
        frame.payload.constData());

    if (info->magic != rpc::DEVICE_INFO_MAGIC) {
        qWarning() << "Device info bad magic:" << Qt::hex << info->magic;
        return;
    }

    m_deviceInfo.fwMajor = info->fw_version_major;
    m_deviceInfo.fwMinor = info->fw_version_minor;
    m_deviceInfo.fwBuild = info->fw_version_build;
    m_deviceInfo.fwRC    = info->fw_version_rc;

    m_deviceInfo.activeBank = info->active_bank;
    m_deviceInfo.batteryLevel = info->battery_level;
    m_deviceInfo.batteryCharging = info->battery_charging;
    m_deviceInfo.sdCardPresent = info->sd_card_present;
    m_deviceInfo.sdTotalKB = info->sd_total_kb;
    m_deviceInfo.sdFreeKB = info->sd_free_kb;
    m_deviceInfo.esp32Ready = info->esp32_ready;
    m_deviceInfo.esp32Version = QString::fromLatin1(info->esp32_version,
        static_cast<int>(strnlen(info->esp32_version, 32)));
    m_deviceInfo.ismBandRegion = info->ism_band_region;
    m_deviceInfo.opMode = info->op_mode;
    m_deviceInfo.southpawMode = info->southpaw_mode;
    m_deviceInfo.c3Revision = info->c3_revision;

    // Extended battery detail (check offset of charge_fault + 1 = 67 bytes)
    constexpr int EXTENDED_BATT_SIZE = offsetof(rpc::DeviceInfoPayload, charge_fault) + 1;
    if (frame.payload.size() >= EXTENDED_BATT_SIZE) {
        m_deviceInfo.batteryVoltageMv = info->batt_voltage_mv;
        m_deviceInfo.batteryCurrentMa = info->batt_current_ma;
        m_deviceInfo.batteryTempC     = info->batt_temp_c;
        m_deviceInfo.batteryHealth    = info->batt_health;
        m_deviceInfo.chargeState      = info->charge_state;
        m_deviceInfo.chargeFault      = info->charge_fault;
    }

    // Firmware variant (appended after charge_fault): 0=normal, 1=recovery, 2=restore host
    constexpr int FW_VARIANT_SIZE = offsetof(rpc::DeviceInfoPayload, fw_variant) + 1;
    m_deviceInfo.fwVariant = (frame.payload.size() >= FW_VARIANT_SIZE) ? info->fw_variant : 0;

    // Live remote-app transport bits (Wi-Fi=bit0, Bluetooth Direct=bit1).
    // Older firmware that doesn't send it reads as "not connected".
    constexpr int LINK_ACTIVE_SIZE = offsetof(rpc::DeviceInfoPayload, link_active) + 1;
    m_deviceInfo.linkStatus = (frame.payload.size() >= LINK_ACTIVE_SIZE) ? info->link_active : 0;

    emit deviceInfoUpdated();
}

void M1Device::handleScreenFrame(const rpc::Frame &frame)
{
    // Serial (USB) screen path: frames still arrive as CMD_SCREEN_FRAME over the
    // control link. Decode here on the GUI thread (cheap, serial-only) and push
    // the finished image the same way the WiFi worker does. (WiFi screen frames
    // never come through here — they arrive over UDP via onWifiScreenFrame().)
    if (m_screenBuffer.update(frame.payload)) {
        m_lastScreenImage = m_screenBuffer.toImage();
        m_screenFrameCount++;
        emit screenImageReady(m_lastScreenImage);
        emit screenFrameReceived();
    } else {
        qWarning() << "SCREEN: rejected frame, payload=" << frame.payload.size()
                   << "(expected" << rpc::SCREEN_FB_SIZE << ")";
    }
}

void M1Device::handleFwInfoResp(const rpc::Frame &frame)
{
    // Minimum size: active_bank(2) + 2 * old BankInfo(13) = 28 bytes
    constexpr int MIN_FW_INFO_SIZE = 28;
    qDebug() << "FW_INFO_RESP payload:" << frame.payload.size()
             << "bytes, need:" << sizeof(rpc::FwInfoPayload)
             << "(min:" << MIN_FW_INFO_SIZE << ")";
    if (frame.payload.size() < MIN_FW_INFO_SIZE) {
        qWarning() << "FW_INFO_RESP too short, dropping";
        return;
    }

    // Old firmware sends 28 bytes (2 + 13*2), new sends 70 (2 + 34*2).
    // A flat memcpy would misalign bank2 data into bank1's new fields.
    // Parse each bank at its correct offset based on per-bank size.
    rpc::FwInfoPayload local;
    memset(&local, 0, sizeof(local));

    const uint8_t *raw = reinterpret_cast<const uint8_t*>(frame.payload.constData());
    int payloadSize = frame.payload.size();

    // active_bank is always first 2 bytes
    memcpy(&local.active_bank, raw, 2);

    // Determine per-bank size from payload
    int perBankSize = (payloadSize - 2) / 2;
    int copyBank = qMin(perBankSize, static_cast<int>(sizeof(rpc::FwBankInfo)));
    if (perBankSize > 0) {
        memcpy(&local.bank1, raw + 2, copyBank);
        memcpy(&local.bank2, raw + 2 + perBankSize, copyBank);
    }
    const auto *fw = &local;

    QJsonObject info;
    info["activeBank"] = static_cast<int>(fw->active_bank);

    auto bankToJson = [](const rpc::FwBankInfo &b) {
        QJsonObject obj;
        obj["major"] = b.fw_version_major;
        obj["minor"] = b.fw_version_minor;
        obj["build"] = b.fw_version_build;
        obj["rc"]    = b.fw_version_rc;
        obj["crcValid"] = b.crc_valid != 0;
        obj["imageSize"] = static_cast<int>(b.image_size);
        obj["c3Revision"] = b.c3_revision;
        // Build date is a fixed 20-byte null-terminated string
        obj["buildDate"] = QString::fromLatin1(b.build_date, 19).trimmed();
        return obj;
    };
    info["bank1"] = bankToJson(fw->bank1);
    info["bank2"] = bankToJson(fw->bank2);

    qDebug() << "FW_INFO: payload" << frame.payload.size() << "bytes, perBankSize" << perBankSize;
    qDebug() << "FW_INFO: bank1 v" << fw->bank1.fw_version_major
             << "." << fw->bank1.fw_version_minor
             << "." << fw->bank1.fw_version_build
             << "c3rev=" << fw->bank1.c3_revision
             << "date=" << QString::fromLatin1(fw->bank1.build_date, 19);
    qDebug() << "FW_INFO: bank2 v" << fw->bank2.fw_version_major
             << "." << fw->bank2.fw_version_minor
             << "." << fw->bank2.fw_version_build
             << "c3rev=" << fw->bank2.c3_revision
             << "date=" << QString::fromLatin1(fw->bank2.build_date, 19);
    qDebug() << "FW_INFO: activeBank=" << fw->active_bank;
    emit fwInfoReceived(info);
}

void M1Device::handleFileListResp(const rpc::Frame &frame)
{
    // Parse file entries from payload
    QJsonArray entries;
    const uint8_t *data = reinterpret_cast<const uint8_t*>(frame.payload.constData());
    int remaining = frame.payload.size();
    int offset = 0;

    qDebug() << "FILE_LIST_RESP: payload" << remaining << "bytes";

    // First bytes: path string (null-terminated)
    if (remaining < 1) {
        qWarning() << "FILE_LIST_RESP: empty payload";
        return;
    }
    QString path = QString::fromUtf8(frame.payload.constData());
    offset = static_cast<int>(path.toUtf8().size()) + 1;  // skip null terminator

    qDebug() << "FILE_LIST_RESP: path =" << path << ", data offset =" << offset
             << ", remaining =" << (remaining - offset);

    // Remaining: repeated FileEntry structures
    while (offset + 9 < remaining) {  // minimum: is_dir(1) + size(4) + date(2) + time(2) + name(1)
        QJsonObject entry;
        entry["isDir"] = data[offset] != 0;
        uint32_t fsize = data[offset+1] | (data[offset+2]<<8) |
                         (data[offset+3]<<16) | (data[offset+4]<<24);
        entry["size"] = static_cast<int>(fsize);
        offset += 9;  // skip is_dir + size + date + time

        // Read null-terminated name
        int nameStart = offset;
        while (offset < remaining && data[offset] != 0) offset++;
        entry["name"] = QString::fromUtf8(
            reinterpret_cast<const char*>(data + nameStart), offset - nameStart);
        offset++;  // skip null

        qDebug() << "  entry:" << entry["name"].toString()
                 << (entry["isDir"].toBool() ? "[DIR]" : "")
                 << entry["size"].toInt() << "bytes";

        entries.append(entry);
    }

    qDebug() << "FILE_LIST_RESP: parsed" << entries.size() << "entries";
    emit fileListReceived(path, entries);
}

void M1Device::handleFileReadData(const rpc::Frame &frame)
{
    if (!m_fileDownloadActive || frame.payload.size() < 4)
        return;

    const auto *data = reinterpret_cast<const unsigned char *>(frame.payload.constData());
    const uint32_t offset = uint32_t(data[0]) | (uint32_t(data[1]) << 8) |
                            (uint32_t(data[2]) << 16) | (uint32_t(data[3]) << 24);
    if (offset != uint32_t(m_fileDownloadBuf.size())) {
        m_fileDownloadTimeout.stop();
        m_fileDownloadBuf.clear();
        m_fileDownloadDest.clear();
        m_fileDownloadActive = false;
        emit fileOperationError("Download stream was out of order");
        return;
    }

    // First 4 bytes = offset, rest = data. The M1 firmware reads files in
    // 1024-byte blocks, so the first short block terminates the stream.
    constexpr int FILE_READ_CHUNK_SIZE = 1024;
    const int dataSize = frame.payload.size() - 4;
    m_fileDownloadBuf.append(frame.payload.mid(4));
    m_fileDownloadTimeout.start(10000);

    if (dataSize < FILE_READ_CHUNK_SIZE) {
        m_fileDownloadTimeout.stop();
        // Write to local file
        const QString dest = m_fileDownloadDest;
        QFile outFile(dest);
        if (outFile.open(QIODevice::WriteOnly)) {
            outFile.write(m_fileDownloadBuf);
            outFile.close();
            m_fileDownloadBuf.clear();
            m_fileDownloadDest.clear();
            m_fileDownloadActive = false;
            emit fileDownloadComplete(dest);
        } else {
            m_fileDownloadBuf.clear();
            m_fileDownloadDest.clear();
            m_fileDownloadActive = false;
            emit fileOperationError("Cannot write to: " + dest);
        }
    }
}

void M1Device::handleAppListResp(const rpc::Frame &frame, bool includesVersion)
{
    m_appListTimeout.stop();
    m_appListRetryTimer.stop();
    m_appListPending = false;
    m_appListUsingExtended = false;
    m_appListBusyRetries = 0;

    // Legacy payload: [count] then [nl][name][fl][file][cl][category]. The
    // extended command appends [vl][version] to each entry.
    const QByteArray &p = frame.payload;
    QVariantList apps;
    if (p.isEmpty()) {
        emit appListReceived(apps);
        return;
    }

    const auto *d = reinterpret_cast<const unsigned char *>(p.constData());
    int total = p.size();
    int count = d[0];
    int off = 1;

    auto readStr = [&](QString &out) -> bool {
        if (off >= total) return false;
        int len = d[off++];
        if (off + len > total) return false;
        out = QString::fromUtf8(reinterpret_cast<const char *>(d + off), len);
        off += len;
        return true;
    };

    for (int i = 0; i < count; i++) {
        QString name, file, cat, version;
        if (!readStr(name) || !readStr(file) || !readStr(cat))
            break;   // truncated/malformed — stop cleanly with what we parsed
        if (includesVersion && !readStr(version))
            break;
        QVariantMap app;
        app["name"]     = name;
        app["file"]     = file;
        app["category"] = cat;
        app["version"]  = version;
        apps.append(app);
    }

    qDebug() << (includesVersion ? "APP_LIST_EXT:" : "APP_LIST:")
             << "parsed" << apps.size() << "of" << count << "apps";
    emit appListReceived(apps);
}

// MENU_LIST response: u8 nCats, per cat { u8 keyLen, key, u8 nItems,
// per item { u8 type(0=builtin,1=app), u8 tLen, title, u8 fLen, file } }.
void M1Device::handleMenuListResp(const rpc::Frame &frame)
{
    const QByteArray &p = frame.payload;
    QVariantList cats;
    int i = 0;
    auto have = [&](int n) { return i + n <= p.size(); };

    if (!have(1)) { emit menuListReceived(cats); return; }
    int nCats = static_cast<uint8_t>(p[i++]);
    for (int c = 0; c < nCats && have(1); ++c) {
        int keyLen = static_cast<uint8_t>(p[i++]);
        if (!have(keyLen)) break;
        QString key = QString::fromLatin1(p.constData() + i, keyLen); i += keyLen;
        if (!have(1)) break;
        int nItems = static_cast<uint8_t>(p[i++]);
        QVariantList items;
        for (int k = 0; k < nItems && have(1); ++k) {
            int type = static_cast<uint8_t>(p[i++]);
            if (!have(1)) break;
            int tLen = static_cast<uint8_t>(p[i++]);
            if (!have(tLen)) break;
            QString title = QString::fromUtf8(p.constData() + i, tLen); i += tLen;
            if (!have(1)) break;
            int fLen = static_cast<uint8_t>(p[i++]);
            if (!have(fLen)) break;
            QString file = QString::fromLatin1(p.constData() + i, fLen); i += fLen;
            QVariantMap it;
            it["title"] = title;
            it["type"]  = (type == 1) ? QStringLiteral("app") : QStringLiteral("builtin");
            it["file"]  = file;
            items.append(it);
        }
        QVariantMap cat;
        cat["key"]   = key;
        cat["items"] = items;
        cats.append(cat);
    }
    qDebug() << "MENU_LIST: parsed" << cats.size() << "categories";
    emit menuListReceived(cats);
}

void M1Device::handleAck(const rpc::Frame &frame)
{
    // NOTE: no blanket "RPC ACK received" log here — an ACK is the normal reply to
    // every button press / screen start-stop / GPIO write / file op / set-log-level,
    // so logging each one floods the Debug Terminal with thousands of lines. The
    // meaningful ACKs (bank erase/swap, below) are logged where they matter.

    // Bank erase ACK — inactive bank has been wiped
    if (m_bankErasePending) {
        m_bankErasePending = false;
        resumeKeepaliveIfIdle();
        qDebug() << "Bank erase: ACK received, inactive bank wiped";
        emit bankEraseComplete();
        return;
    }

    // Bank swap ACK — device accepted swap and is about to reboot
    if (m_bankSwapPending) {
        m_bankSwapPending = false;
        qDebug() << "Bank swap: ACK received, device will reboot";
        emit bankSwapStarted();
        // Proactively close so auto-reconnect does a clean full reinit.
        // Without this, a fast reboot may not trigger a serial ResourceError,
        // leaving stale state (no fresh deviceInfo, locked update paths).
        QTimer::singleShot(500, this, [this]() {
            if (isConnected()) {
                qInfo() << "Bank swap: closing connection for clean reconnect";
                m_transport->close();
            }
        });
        return;
    }

    // FW update state machine takes priority
    if (m_fwUpdateState != FwUpdateState::Idle) {
        switch (m_fwUpdateState) {
        case FwUpdateState::WaitingStartAck:
            qDebug() << "FW update: START ACK'd, sending data...";
            m_fwUpdateState = FwUpdateState::SendingData;
            m_fwUpdateTimeout.start(10000);  // 10s per chunk
            fwUpdateSendNextChunk();
            return;
        case FwUpdateState::SendingData:
            m_fwUpdateTimeout.start(10000);  // reset for next chunk
            fwUpdateSendNextChunk();
            return;
        case FwUpdateState::WaitingFinishAck:
            qDebug() << "FW update: FINISH ACK'd, update complete!";
            m_fwUpdateTimeout.stop();
            m_fwUpdateState = FwUpdateState::Idle;
            m_fwUpdateData.clear();
            resumeKeepaliveIfIdle();
            emit fwUpdateComplete();
            return;
        default:
            break;
        }
    }

    // ESP32 update state machine
    if (m_espUpdateState != EspUpdateState::Idle) {
        switch (m_espUpdateState) {
        case EspUpdateState::WaitingStartAck:
            qDebug() << "ESP32 update: START ACK'd, sending data...";
            m_espUpdateState = EspUpdateState::SendingData;
            m_espUpdateTimeout.start(30000);
            emit espUpdateStatus("Writing firmware...");
            espUpdateSendNextChunk();
            return;
        case EspUpdateState::SendingData:
            m_espUpdateTimeout.start(30000);
            espUpdateSendNextChunk();
            return;
        case EspUpdateState::WaitingFinishAck:
            qDebug() << "ESP32 update: FINISH ACK'd, upload complete!";
            m_espUpdateTimeout.stop();
            m_espUpdateState = EspUpdateState::Idle;
            m_espUpdateData.clear();
            resumeKeepaliveIfIdle();
            emit espUpdateComplete();
            return;
        default:
            break;
        }
    }

    // File upload state machine
    if (m_fileUploadState != FileUploadState::Idle
        && frame.seq == m_fileUploadPendingSeq) {
        switch (m_fileUploadState) {
        case FileUploadState::WaitingStartAck:
            qDebug() << "File upload: START ACK'd, sending data...";
            m_fileUploadState = FileUploadState::SendingData;
            fileUploadSendNextChunk();
            return;
        case FileUploadState::SendingData:
            m_fileUploadInflightChunk.clear();
            m_fileUploadChunkAttempts = 0;
            fileUploadSendNextChunk();
            return;
        case FileUploadState::WaitingFinishAck:
            qDebug() << "File upload: FINISH ACK'd, upload complete!";
            resetFileUploadTransferState();
            if (m_uploadQueueIndex >= 0) {
                advanceUploadQueue();
            } else {
                resumeKeepaliveIfIdle();
                emit fileUploadComplete();
            }
            return;
        default:
            break;
        }
    }

    uint8_t pending = m_pendingFileCmd;
    m_pendingFileCmd = 0;

    switch (pending) {
    case rpc::CMD_FILE_DELETE:
    case rpc::CMD_FILE_DELETE_TREE:
        qDebug() << "File delete confirmed";
        emit fileDeleteComplete();
        break;
    case rpc::CMD_FILE_RENAME:
        qDebug() << "File rename/move confirmed";
        emit fileRenameComplete();
        break;
    case rpc::CMD_FILE_MKDIR:
        qDebug() << "Mkdir confirmed";
        if (m_mkdirQueueIndex >= 0) {
            advanceMkdirQueue();
        } else {
            emit fileMkdirComplete();
        }
        break;
    case rpc::CMD_SD_UNMOUNT:
        qDebug() << "SD unmount confirmed";
        m_sdMounted = false;
        emit sdMountChanged(false);
        break;
    case rpc::CMD_SD_MOUNT:
        qDebug() << "SD mount confirmed";
        m_sdMounted = true;
        emit sdMountChanged(true);
        break;
    default:
        // Absorb stale ACK from a timed-out ESP32 flash attempt — only if
        // no active state machine claimed this ACK (prevents eating ACKs
        // that belong to a subsequent operation).
        if (m_espUpdateStaleNack) {
            m_espUpdateStaleNack = false;
            qDebug() << "Consumed stale ESP32 ACK after timeout";
        }
        break;
    }
}

void M1Device::handleNack(const rpc::Frame &frame)
{
    uint8_t errCode = 0;
    if (!frame.payload.isEmpty()) {
        errCode = static_cast<uint8_t>(frame.payload.at(0));
    }

    QString errMsg;
    switch (errCode) {
    case rpc::ERR_UNKNOWN_CMD:     errMsg = "Unknown command"; break;
    case rpc::ERR_INVALID_PAYLOAD: errMsg = "Invalid payload"; break;
    case rpc::ERR_BUSY:            errMsg = "Device busy"; break;
    case rpc::ERR_SD_NOT_READY:    errMsg = "SD card not ready"; break;
    case rpc::ERR_FILE_NOT_FOUND:  errMsg = "File not found"; break;
    case rpc::ERR_DIR_NOT_EMPTY:   errMsg = "Folder not empty"; break;
    case rpc::ERR_FLASH_ERROR:     errMsg = "Flash error"; break;
    case rpc::ERR_CRC_MISMATCH:    errMsg = "CRC mismatch"; break;
    case rpc::ERR_SIZE_TOO_LARGE:  errMsg = "Size too large"; break;
    case rpc::ERR_BANK_EMPTY:      errMsg = "Inactive bank has no valid firmware — cannot swap"; break;
    case rpc::ERR_ESP_FLASH: {
        // Parse sub-error from 2nd payload byte if present
        uint8_t sub = (frame.payload.size() >= 2)
                      ? static_cast<uint8_t>(frame.payload.at(1)) : 0;
        switch (sub) {
        case rpc::ESP_SUB_CONNECT:
            errMsg = "ESP32 flash failed: cannot connect to ROM bootloader.\n\n"
                     "The M1 could not establish communication with the ESP32.\n"
                     "Restart qMonstatek, reboot the M1, and try again.";
            break;
        case rpc::ESP_SUB_ERASE:
            errMsg = "ESP32 flash failed: flash erase error.\n\n"
                     "The ESP32 flash could not be erased. This may indicate a hardware issue.\n"
                     "Restart qMonstatek, reboot the M1, and try again.";
            break;
        case rpc::ESP_SUB_WRITE:
            errMsg = "ESP32 flash failed: data transfer interrupted.\n\n"
                     "Communication was lost during the flash write.\n"
                     "Restart qMonstatek, reboot the M1, and try again.";
            break;
        case rpc::ESP_SUB_VERIFY: {
            errMsg = "ESP32 flash failed: MD5 verification mismatch.\n\n"
                     "The data written to flash does not match what was sent. "
                     "This can happen due to signal noise during transfer.";
            // Extended diagnostic payload (74 bytes):
            // [2-5] total_hashed LE, [6-9] image_size LE,
            // [10-41] expected MD5 hex, [42-73] actual MD5 hex
            if (frame.payload.size() >= 74) {
                QByteArray expectedMd5 = frame.payload.mid(10, 32);
                QByteArray actualMd5 = frame.payload.mid(42, 32);
                errMsg += QString("\n\n  Expected MD5: %1\n  Actual MD5:   %2")
                          .arg(QString::fromLatin1(expectedMd5))
                          .arg(QString::fromLatin1(actualMd5));
            }
            errMsg += "\n\nRestart qMonstatek, reboot the M1, and try again.\n"
                      "If this error persists, ensure the firmware binary was built correctly.";
            break;
        }
        default:
            errMsg = "ESP32 flash failed: unknown error.\n\n"
                     "Restart qMonstatek, reboot the M1, and try again.";
            break;
        }
        break;
    }
    default:                       errMsg = QString("Error code %1").arg(errCode); break;
    }

    qWarning() << "RPC NACK:" << errMsg;

    if (m_appListPending) {
        m_appListTimeout.stop();
        if (errCode == rpc::ERR_BUSY && isConnected() && m_appListBusyRetries < 3) {
            ++m_appListBusyRetries;
            qInfo() << "APP_LIST busy; retrying" << m_appListBusyRetries << "of 3";
            m_appListRetryTimer.start(350);
            return;
        }
        if (m_appListUsingExtended && errCode == rpc::ERR_UNKNOWN_CMD) {
            qDebug() << "APP_LIST_EXT unsupported; falling back to legacy APP_LIST";
            m_appListUsingExtended = false;
            m_appListBusyRetries = 0;
            m_appListTimeout.start(8000);
            sendCommand(rpc::CMD_APP_LIST, QByteArray());
            return;
        }
        m_appListPending = false;
        m_appListUsingExtended = false;
        m_appListBusyRetries = 0;
        emit appListError(errMsg);
        return;
    }

    if (m_fileDownloadActive) {
        m_fileDownloadTimeout.stop();
        const QString dest = m_fileDownloadDest;
        m_fileDownloadBuf.clear();
        m_fileDownloadDest.clear();
        m_fileDownloadActive = false;
        if (errCode == rpc::ERR_FILE_NOT_FOUND)
            emit fileDownloadMissing(dest);
        else
            emit fileOperationError("Download failed: " + errMsg);
        return;
    }

    // Bank erase NACK — erase failed
    if (m_bankErasePending) {
        m_bankErasePending = false;
        resumeKeepaliveIfIdle();
        qWarning() << "Bank erase failed:" << errMsg;
        emit bankEraseError(errMsg);
        return;
    }

    // Bank swap NACK — swap was refused
    if (m_bankSwapPending) {
        m_bankSwapPending = false;
        qWarning() << "Bank swap refused:" << errMsg;
        emit bankSwapError(errMsg);
        return;
    }

    // If fw update is in progress, abort it
    if (m_fwUpdateState != FwUpdateState::Idle) {
        qWarning() << "FW update aborted due to NACK";
        m_fwUpdateTimeout.stop();
        m_fwUpdateState = FwUpdateState::Idle;
        m_fwUpdateData.clear();
        resumeKeepaliveIfIdle();
        emit fwUpdateError(errMsg);
        return;
    }

    // If ESP32 update is in progress, abort it
    if (m_espUpdateState != EspUpdateState::Idle) {
        qWarning() << "ESP32 update failed:" << errMsg;
        m_espUpdateTimeout.stop();
        m_espUpdateState = EspUpdateState::Idle;
        m_espUpdateData.clear();
        resumeKeepaliveIfIdle();
        emit espUpdateError(errMsg);
        return;
    }

    // Only a NACK for the in-flight command may abort an upload. An unrelated
    // deferred operation used to be able to kill a healthy transfer here.
    if (m_fileUploadState != FileUploadState::Idle
        && frame.seq == m_fileUploadPendingSeq) {
        if (m_fileUploadState == FileUploadState::WaitingStartAck
            && errCode == rpc::ERR_BUSY && isConnected()
            && m_fileUploadStartAttempts < 3) {
            qInfo() << "File upload: device busy on START; retrying shortly";
            m_fileUploadTimeout.stop();
            QTimer::singleShot(250, this, [this]() {
                if (m_fileUploadState == FileUploadState::WaitingStartAck
                    && isConnected()) {
                    fileUploadSendStart();
                }
            });
            return;
        }
        qWarning() << "File upload aborted due to NACK:" << errMsg;
        resetFileUploadTransferState();
        m_uploadQueue.clear();
        m_uploadQueueIndex = -1;
        m_mkdirQueue.clear();
        m_mkdirQueueIndex = -1;
        resumeKeepaliveIfIdle();
        emit fileOperationError("Upload failed: " + errMsg);
        return;
    }

    // Absorb stale NACK from a timed-out ESP32 flash attempt — only if
    // no active state machine claimed this NACK.
    if (m_espUpdateStaleNack) {
        m_espUpdateStaleNack = false;
        qDebug() << "Consumed stale ESP32 NACK after timeout";
        return;
    }

    m_pendingFileCmd = 0;
    emit errorOccurred(errMsg);
}

void M1Device::onTransportConnected(bool connected)
{
    if (connected) {
        const bool wifi = m_transport && m_transport->transportName() == "WiFi";
        if (wifi) {
            m_wifiWasConnected = true;
            m_wifiReconnectAttempts = 0;
            m_wifiReconnectTimer.stop();
        }
        // WiFi open() is async — start the session now that we are connected.
        if (m_pendingSessionStart) {
            m_pendingSessionStart = false;
            startSession();
        }
        // Re-arm the UDP screen stream after a WiFi reconnect: the ESP clears its
        // UDP target on every accept, so a fresh SCREEN_START is required or the
        // screen stays black. Delay a little so the relay/session settles first.
        if (wifi && m_screenWanted) {
            QTimer::singleShot(500, this, [this]() {
                if (m_screenWanted && isConnected())
                    startScreenStream(m_screenFps);
            });
        }
        emit connectionChanged(true);
        return;
    }

    {
        QString lastPort = m_transport ? m_transport->targetName() : QString();

        m_keepaliveSuspended = false;
        m_pingTimer.stop();
        m_codec.reset();
        m_deviceInfo = DeviceInfo{};
        m_screenStreaming = false;
        m_bankSwapPending = false;
        m_appListTimeout.stop();
        m_appListRetryTimer.stop();
        m_appListUsingExtended = false;
        m_appListBusyRetries = 0;
        if (m_appListPending) {
            m_appListPending = false;
            emit appListError("Device disconnected while loading installed apps");
        }
        if (m_fileDownloadActive) {
            m_fileDownloadTimeout.stop();
            m_fileDownloadBuf.clear();
            m_fileDownloadDest.clear();
            m_fileDownloadActive = false;
            emit fileOperationError("Device disconnected while reading a file");
        }
        m_fwUpdateTimeout.stop();
        if (m_fwUpdateState != FwUpdateState::Idle) {
            m_fwUpdateState = FwUpdateState::Idle;
            m_fwUpdateData.clear();
            emit fwUpdateError("Device disconnected during firmware update");
        }
        m_espUpdateTimeout.stop();
        m_espUpdateStaleNack = false;
        if (m_espUpdateState != EspUpdateState::Idle) {
            m_espUpdateState = EspUpdateState::Idle;
            m_espUpdateData.clear();
            emit espUpdateError("Device disconnected during ESP32 update");
        }
        if (m_fileUploadState != FileUploadState::Idle) {
            resetFileUploadTransferState();
            emit fileOperationError("Device disconnected during file upload");
        }
        m_uploadQueue.clear();
        m_uploadQueueIndex = -1;
        m_mkdirQueue.clear();
        m_mkdirQueueIndex = -1;
        m_sdMounted = true;  // reset to default on disconnect
        emit screenStreamingChanged(false);

        const bool wifi = m_transport && m_transport->transportName() == "WiFi";

        if (wifi) {
            // WiFi TCP auto-reconnect/backoff (§7): only for real drops after a
            // successful connect, never on a user-initiated close.
            if (!m_userDisconnecting && m_wifiWasConnected && !m_wifiTarget.isEmpty()
                && m_wifiReconnectAttempts < WIFI_RECONNECT_MAX) {
                const int delay = qMin(10000, 1000 << qMin(m_wifiReconnectAttempts, 3));
                qInfo() << "WiFi: unexpected disconnect — reconnect in" << delay
                        << "ms (attempt" << (m_wifiReconnectAttempts + 1) << ")";
                if (m_mdns)
                    m_mdns->startScan();   // re-resolve the target via mDNS
                m_wifiReconnectTimer.start(delay);
            }
        } else if (!m_userDisconnecting && !lastPort.isEmpty()) {
            // Serial: tell discovery to forget the port, but do not rely on
            // its next deviceFound edge. USB reset can report a stale COM name
            // that still fails to open (QSerialPort error 8) for a short time.
            qInfo() << "Unexpected disconnect on" << lastPort
                    << "— waiting for USB re-enumeration";
            m_discovery.forgetPort(lastPort);
            m_serialReconnectAttempts = 0;
            scheduleSerialReconnect(lastPort, 1500);
        }
        m_userDisconnecting = false;
    }
    emit connectionChanged(connected);
}

void M1Device::onDeviceFound(const QString &portName)
{
    if (!m_autoConnect || isConnected())
        return;

    // A reboot reconnect is already waiting for the operating system to finish
    // creating the CDC node.  Retain a possibly new COM number, but let that
    // timer perform the open instead of racing the driver with this signal.
    if (m_serialReconnectTimer.isActive() || !m_serialReconnectPort.isEmpty()) {
        m_serialReconnectPort = portName;
        return;
    }

    if (m_autoConnect) {
        qInfo() << "Auto-connecting to" << portName;
        if (!connectToDevice(portName)) {
            m_serialReconnectAttempts = 0;
            scheduleSerialReconnect(portName, 750);
        }
    }
}

void M1Device::scheduleSerialReconnect(const QString &portName, int delayMs)
{
    if (!m_autoConnect || isConnected() || portName.isEmpty())
        return;

    m_serialReconnectPort = portName;
    if (!m_serialReconnectTimer.isActive())
        m_serialReconnectTimer.start(qMax(0, delayMs));
}

void M1Device::trySerialReconnect()
{
    if (!m_autoConnect || isConnected() || m_serialReconnectPort.isEmpty())
        return;

    if (m_serialReconnectAttempts >= SERIAL_RECONNECT_MAX) {
        qWarning() << "USB reconnect gave up after" << m_serialReconnectAttempts
                   << "attempts on" << m_serialReconnectPort;
        m_serialReconnectPort.clear();
        return;
    }

    ++m_serialReconnectAttempts;
    qInfo() << "USB reconnect attempt" << m_serialReconnectAttempts
            << "on" << m_serialReconnectPort;
    if (connectToDevice(m_serialReconnectPort))
        return;

    // 0.5, 1, then 2 seconds between attempts. This is long enough for the
    // Windows CDC driver to complete re-enumeration without making a normal
    // reset feel sluggish.
    const int delay = qMin(2000, 500 << qMin(m_serialReconnectAttempts - 1, 2));
    m_serialReconnectTimer.start(delay);
}

void M1Device::onDeviceLost(const QString &portName)
{
    // Only applies to USB (serial) connections
    if (m_transport == &m_serialTransport &&
        isConnected() && m_serialTransport.portName() == portName) {
        qInfo() << "Device lost:" << portName;
        // Don't call disconnect() — it sets m_userDisconnecting which
        // skips forgetPort() in onTransportConnected(false) and blocks
        // auto-reconnect when the device reappears.
        m_pingTimer.stop();
        m_transport->close();
    }
}

/* ──────────── WiFi worker + reconnect ──────────── */

void M1Device::onWifiScreenFrame(const QImage &image)
{
    // Pushed from the worker thread (already decoded + upscaled). No conversion
    // happens on the GUI thread — we just hold and forward the finished frame.
    m_lastScreenImage = image;
    m_screenFrameCount++;
    emit screenImageReady(image);
    emit screenFrameReceived();
}

void M1Device::onInboundActivity()
{
    // Any inbound TCP byte keeps the link alive (§3), even without a full frame.
    m_lastInboundMs = QDateTime::currentMSecsSinceEpoch();
}

void M1Device::tryWifiReconnect()
{
    if (isConnected())
        return;
    m_wifiReconnectAttempts++;
    qInfo() << "WiFi: reconnect attempt" << m_wifiReconnectAttempts
            << "to" << m_wifiTarget;
    connectToDeviceWifi(m_wifiTarget);
}

void M1Device::setMdnsDiscovery(MdnsDiscovery *mdns)
{
    m_mdns = mdns;
    if (!m_mdns)
        return;

    // While an auto-reconnect is in progress, adopt a freshly resolved address
    // for the M1 (its IP may have changed across the reconnect window).
    connect(m_mdns, &MdnsDiscovery::serviceFound, this,
            [this](const QString &name, const QString &address, int port) {
                Q_UNUSED(name);
                if (isConnected() || !m_wifiWasConnected || m_wifiReconnectAttempts == 0)
                    return;
                const QString t = address + ":" + QString::number(port);
                if (t != m_wifiTarget) {
                    qInfo() << "WiFi: mDNS re-resolved target" << m_wifiTarget
                            << "->" << t;
                    m_wifiTarget = t;
                }
            });
}
