#include <Arduino.h>
#include <WiFi.h>
#include <WebServer.h>
#include <DNSServer.h>
#include <Wire.h>
#include <SPI.h>
#include <SD.h>
#include <Adafruit_PN532.h>

#define SD_CS    10
#define SD_MOSI  11
#define SD_SCK   12
#define SD_MISO  13

#define NFC_SDA  8
#define NFC_SCL  9

const char* PHOTOS_DIR = "/photos";
const unsigned long WIFI_TIMEOUT_MS = 180000;

const byte DNS_PORT = 53;
DNSServer dnsServer;
WebServer server(80);
Adafruit_PN532 nfc(NFC_SDA, NFC_SCL);

String apSSID = "";
String apPass = "";
String sessionToken = "";
unsigned long sessionStartTime = 0;
bool wifiActive = false;

String generateRandomString(int len) {
  const char charset[] = "abcdefghijkmnpqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789";
  String res = "";
  for (int i = 0; i < len; i++) {
    res += charset[esp_random() % (sizeof(charset) - 1)];
  }
  return res;
}

void buildNdefWifiRecord(uint8_t* buffer, size_t* length) {
  String wifiStr = "WIFI:S:" + apSSID + ";T:WPA;P:" + apPass + ";;";
  uint8_t langLen = 2;
  uint8_t payloadLen = 1 + langLen + wifiStr.length();
  uint8_t ndefLen = 4 + payloadLen;

  buffer[0] = 0x00;
  buffer[1] = ndefLen;
  buffer[2] = 0xD1;
  buffer[3] = 0x01;
  buffer[4] = payloadLen;
  buffer[5] = 0x54;
  buffer[6] = 0x02;
  buffer[7] = 'e';
  buffer[8] = 'n';

  memcpy(&buffer[9], wifiStr.c_str(), wifiStr.length());
  *length = 2 + ndefLen;
}

void handleRoot() {
  String clientIP = server.client().remoteIP().toString();
  String html = "<!DOCTYPE html><html><head><meta charset='utf-8'>";
  html += "<meta name='viewport' content='width=device-width, initial-scale=1, maximum-scale=1, user-scalable=no'>";
  html += "<title>Protected Gallery</title>";
  html += "<style>";
  html += "body{margin:0;padding:16px;background:#111;color:#fff;font-family:sans-serif;text-align:center;-webkit-user-select:none;user-select:none;transition:filter 0.1s;}";
  html += ".blurred{filter:blur(30px) brightness(0.2);pointer-events:none;}";
  html += ".card{position:relative;margin:16px auto;max-width:600px;border-radius:12px;overflow:hidden;box-shadow:0 4px 12px rgba(0,0,0,0.5);}";
  html += "img{width:100%;display:block;pointer-events:none;-webkit-touch-callout:none;}";
  html += ".shield{position:absolute;top:0;left:0;width:100%;height:100%;z-index:10;background:transparent;}";
  html += ".watermark{position:absolute;top:0;left:0;width:100%;height:100%;z-index:5;display:flex;align-items:center;justify-content:center;pointer-events:none;overflow:hidden;}";
  html += ".wm-text{color:rgba(255,255,255,0.22);font-size:18px;font-weight:bold;transform:rotate(-25deg);white-space:nowrap;letter-spacing:2px;}";
  html += "</style></head><body oncontextmenu='return false;' id='mainBody'>";
  html += "<h3>Защищённый просмотр</h3>";
  html += "<p style='color:#888;font-size:13px;'>Сессия: " + sessionToken.substring(0, 8) + " | IP: " + clientIP + "</p>";

  File dir = SD.open(PHOTOS_DIR);
  if (!dir || !dir.isDirectory()) {
    html += "<p style='color:#ff5252;'>Папка /photos не найдена на карте памяти.</p>";
  } else {
    File file = dir.openNextFile();
    int count = 0;
    while (file) {
      if (!file.isDirectory()) {
        String fname = String(file.name());
        int slashIdx = fname.lastIndexOf('/');
        if (slashIdx >= 0) fname = fname.substring(slashIdx + 1);

        if (fname.endsWith(".jpg") || fname.endsWith(".JPG") || fname.endsWith(".jpeg") || fname.endsWith(".png")) {
          html += "<div class='card'>";
          html += "<div class='shield'></div>";
          html += "<div class='watermark'><div class='wm-text'>ID:" + sessionToken.substring(0, 8) + " • " + clientIP + "</div></div>";
          html += "<img src='/view?file=" + fname + "&t=" + sessionToken + "' loading='lazy'>";
          html += "</div>";
          count++;
        }
      }
      file = dir.openNextFile();
    }
    if (count == 0) html += "<p>В папке /photos нет изображений (.jpg / .png).</p>";
  }

  html += "<script>";
  html += "const b=document.getElementById('mainBody');";
  html += "window.addEventListener('blur',()=>b.classList.add('blurred'));";
  html += "window.addEventListener('focus',()=>b.classList.remove('blurred'));";
  html += "document.addEventListener('visibilitychange',()=>{if(document.hidden)b.classList.add('blurred');else b.classList.remove('blurred');});";
  html += "document.addEventListener('keyup',(e)=>{if(e.key=='PrintScreen'){navigator.clipboard.writeText('');b.classList.add('blurred');}});";
  html += "</script></body></html>";

  server.send(200, "text/html", html);
  sessionStartTime = millis();
}

void handleView() {
  if (!server.hasArg("t") || server.arg("t") != sessionToken || !server.hasArg("file")) {
    server.send(403, "text/plain", "Access Denied");
    return;
  }

  String fname = server.arg("file");
  if (fname.indexOf("..") >= 0 || fname.indexOf('/') >= 0) {
    server.send(400, "text/plain", "Invalid filename");
    return;
  }

  String fullPath = String(PHOTOS_DIR) + "/" + fname;
  File file = SD.open(fullPath, FILE_READ);
  if (!file) {
    server.send(404, "text/plain", "Not found");
    return;
  }

  String mime = "image/jpeg";
  if (fname.endsWith(".png") || fname.endsWith(".PNG")) mime = "image/png";

  server.sendHeader("Content-Disposition", "inline");
  server.sendHeader("Cache-Control", "no-store, no-cache, must-revalidate");
  server.streamFile(file, mime);
  file.close();
  sessionStartTime = millis();
}

void startSecureWifi() {
  apSSID = "Vault_" + generateRandomString(4);
  apPass = generateRandomString(12);
  sessionToken = generateRandomString(16);

  WiFi.mode(WIFI_AP);
  WiFi.softAP(apSSID.c_str(), apPass.c_str(), 1, 0, 1);

  dnsServer.start(DNS_PORT, "*", WiFi.softAPIP());

  server.on("/", handleRoot);
  server.on("/view", handleView);
  server.onNotFound(handleRoot);
  server.begin();

  wifiActive = true;
  sessionStartTime = millis();

  Serial.println("Сеть: " + apSSID + " | Пароль: " + apPass);
}

void setup() {
  Serial.begin(115200);
  delay(500);

  SPI.begin(SD_SCK, SD_MISO, SD_MOSI, SD_CS);
  if (!SD.begin(SD_CS, SPI, 20000000)) {
    Serial.println("Ошибка microSD!");
  } else {
    Serial.println("microSD OK.");
  }

  Wire.begin(NFC_SDA, NFC_SCL);
  nfc.begin();
  if (nfc.getFirmwareVersion()) {
    nfc.SAMConfig();
    Serial.println("PN532 готов.");
  } else {
    Serial.println("Ошибка PN532!");
  }

  startSecureWifi();
}

void loop() {
  if (wifiActive) {
    dnsServer.processNextRequest();
    server.handleClient();

    if (millis() - sessionStartTime > WIFI_TIMEOUT_MS) {
      dnsServer.stop();
      WiFi.softAPdisconnect(true);
      wifiActive = false;
      Serial.println("Wi-Fi отключён по тайм-ауту.");
    }
  }

  uint8_t ndefBuffer[128];
  size_t ndefLength = 0;
  buildNdefWifiRecord(ndefBuffer, &ndefLength);

  if (nfc.AsTarget()) {
    uint8_t cmd[255];
    uint8_t cmdLen = sizeof(cmd);
    if (nfc.getDataTarget(cmd, &cmdLen)) {
      nfc.setDataTarget(ndefBuffer, ndefLength);
    }
  }
}
