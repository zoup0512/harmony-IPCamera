#include "rtmp_publisher.h"
#include <iostream>
#include <sstream>

// Driven by a loopback peer. No camera, platform logging, or external server.
int main(int argc, char** argv) {
  if (argc != 2) return 2;
  ipcam::RtmpPublisher p;
  if (!p.Start(argv[1], 1280, 720, false, nullptr)) {
    std::cout << p.LastError() << std::endl;
    return 0;
  }
  std::cout << "publishing" << std::endl;
  std::string line;
  while (std::getline(std::cin, line) && line != "stop") {
    std::istringstream input(line);
    char track;
    int64_t timestampUs;
    std::string hex;
    if (!(input >> track >> timestampUs >> hex) || hex.size() % 2 != 0) return 2;
    std::vector<uint8_t> bytes;
    for (size_t i = 0; i < hex.size(); i += 2) {
      bytes.push_back(static_cast<uint8_t>(std::stoul(hex.substr(i, 2), nullptr, 16)));
    }
    if (track == 'v') p.SendH264Packet(bytes.data(), bytes.size(), timestampUs);
    else if (track == 'a') p.SendAdtsPacket(bytes.data(), bytes.size(), timestampUs);
    else return 2;
  }
  p.Stop();
  std::cout << p.LastError() << std::endl;
}
