import 'dart:typed_data';
import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:permission_handler/permission_handler.dart';

void main() {
  runApp(const MyApp());
}

class MyApp extends StatelessWidget {
  const MyApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Daly BMS Monitor',
      theme: ThemeData(primarySwatch: Colors.blue),
      home: const BmsHome(),
    );
  }
}

class BmsHome extends StatefulWidget {
  const BmsHome({super.key});

  @override
  State<BmsHome> createState() => _BmsHomeState();
}

class _BmsHomeState extends State<BmsHome> {
  BluetoothDevice? _device;
  BluetoothCharacteristic? _txChar; // FFF2 (Write)
  BluetoothCharacteristic? _rxChar; // FFF1 (Notify)
  List<ScanResult> _scanResults = [];
  bool _isScanning = false;

  double voltage = 0;
  double current = 0;
  double capacity = 0;
  double soc = 0;
  double remainingCapacity = 0;
  double temperature = 0; // New variable for temperature
  List<int> lastFrame = [];

  Timer? _pollTimer;

  @override
  void initState() {
    super.initState();
    _requestPermissions();
    FlutterBluePlus.isScanning.listen((isScanning) {
      setState(() {
        _isScanning = isScanning;
      });
    });
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    _device?.disconnect();
    super.dispose();
  }

  Future<void> _requestPermissions() async {
    await [
      Permission.location,
      Permission.bluetoothScan,
      Permission.bluetoothConnect,
    ].request();
  }

  Future<void> _scanForDevices() async {
    if (!_isScanning) {
      FlutterBluePlus.startScan(timeout: const Duration(seconds: 5));
      FlutterBluePlus.scanResults.listen((results) {
        setState(() {
          _scanResults = results;
        });
      });
    }
  }

  Future<void> _connectToDevice(BluetoothDevice device) async {
    await FlutterBluePlus.stopScan();
    _device = device;
    await _device!.connect();

    List<BluetoothService> services = await _device!.discoverServices();
    for (var service in services) {
      if (service.uuid.toString().toLowerCase().contains("fff0")) {
        for (var c in service.characteristics) {
          if (c.uuid.toString().toLowerCase().contains("fff1")) {
            _rxChar = c;
            await _rxChar!.setNotifyValue(true);
            _rxChar!.value.listen(_onData);
          }
          if (c.uuid.toString().toLowerCase().contains("fff2")) {
            _txChar = c;
          }
        }
      }
    }

    // Start polling once connected
    _startPolling();

    setState(() {});
  }

  void _startPolling() {
    _pollTimer?.cancel();
    _pollTimer = Timer.periodic(const Duration(seconds: 2), (timer) async {
      await _sendRead90();
      await Future.delayed(const Duration(milliseconds: 200));
      await _sendRead94();
      await Future.delayed(const Duration(milliseconds: 200)); // Add delay for 0x96
      await _sendRead96(); // Request 0x96 frame
    });
  }

  void _onData(List<int> data) {
    setState(() {
      lastFrame = data;
    });

    if (data.length >= 13) {
      ByteData bd = ByteData.sublistView(Uint8List.fromList(data));

      if (data[2] == 0x90) {
        int vRaw = bd.getUint16(4, Endian.big);
        int cRaw = bd.getUint16(8, Endian.big);
        int capRaw = bd.getUint16(6, Endian.big);
        int socRaw = bd.getUint16(10, Endian.big);

        setState(() {
          voltage = vRaw / 10.0;
          current = (cRaw - 30000) / 10.0;
          capacity = capRaw / 1000.0;
          soc = socRaw / 10.0;
        });
      }

      if (data[2] == 0x94) {
        int remCapRaw = bd.getUint16(4, Endian.big);
        setState(() {
          remainingCapacity = remCapRaw / 1000.0;
        });
      }

      if (data[2] == 0x96) { // Parse 0x96 response
        // Assuming the first temperature sensor reading is at data[5]
        // and temperature = byte_value - 40
        int tempRaw = data[5];
        setState(() {
          temperature = (tempRaw - 40).toDouble();
        });
      }
    }
  }

  Future<void> _sendRead90() async {
    if (_txChar != null) {
      List<int> cmd = [
        0xA5,
        0x40,
        0x90,
        0x08,
        0x00,
        0x00,
        0x00,
        0x00,
        0x00,
        0x00,
        0x00,
        0x00,
        0x7D,
      ];
      await _txChar!.write(cmd, withoutResponse: false);
    }
  }

  Future<void> _sendRead94() async {
    if (_txChar != null) {
      List<int> cmd = [
        0xA5,
        0x40,
        0x94,
        0x08,
        0x00,
        0x00,
        0x00,
        0x00,
        0x00,
        0x00,
        0x00,
        0x00,
        0x81,
      ];
      await _txChar!.write(cmd, withoutResponse: false);
    }
  }

  Future<void> _sendRead96() async { // New function for 0x96 command
    if (_txChar != null) {
      List<int> cmd = [
        0xA5,
        0x40,
        0x96,
        0x08,
        0x00,
        0x00,
        0x00,
        0x00,
        0x00,
        0x00,
        0x00,
        0x00,
        0x83, // Checksum for 0x96 command
      ];
      await _txChar!.write(cmd, withoutResponse: false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text("Daly BMS Monitor")),
      body: Padding(
        padding: const EdgeInsets.all(16.0),
        child: Column(
          children: [
            ElevatedButton(
              onPressed: _scanForDevices,
              child: Text(_isScanning ? "Scanning..." : "Scan for Devices"),
            ),
            if (_device != null)
              Padding(
                padding: const EdgeInsets.all(8.0),
                child: Text("Connected to: ${_device!.name}"),
              ),
            Expanded(
              child: ListView.builder(
                itemCount: _scanResults.length,
                itemBuilder: (context, index) {
                  final result = _scanResults[index];
                  return ListTile(
                    title: Text(
                      result.device.name.isNotEmpty
                          ? result.device.name
                          : 'Unknown Device',
                    ),
                    subtitle: Text(result.device.remoteId.toString()),
                    trailing: ElevatedButton(
                      onPressed: () => _connectToDevice(result.device),
                      child: const Text('Connect'),
                    ),
                  );
                },
              ),
            ),
            const SizedBox(height: 20),
            Text("Voltage: ${voltage.toStringAsFixed(2)} V"),
            Text("Current: ${current.toStringAsFixed(2)} A"),
            Text("SOC: ${soc.toStringAsFixed(1)} %"),
            Text("Temperature: ${temperature.toStringAsFixed(1)} °C"), // Display temperature
            const SizedBox(height: 20),
            Text(
              "Last Frame: ${lastFrame.map((b) => b.toRadixString(16).padLeft(2, '0')).join(' ')}",
            ),
          ],
        ),
      ),
    );
  }
}
