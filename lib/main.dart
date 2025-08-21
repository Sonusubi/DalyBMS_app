import 'dart:typed_data';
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
  List<int> lastFrame = [];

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

  Future<void> _requestPermissions() async {
    await [Permission.location, Permission.bluetoothScan, Permission.bluetoothConnect].request();
  }

  Future<void> _scanForDevices() async {
    if (!_isScanning) {
      // Start scanning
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

    // Discover services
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
    setState(() {}); // Update UI to show connected status
  }

  void _onData(List<int> data) {
    setState(() {
      lastFrame = data;
    });

    // Parse only if it is 0x90 frame
    if (data.length >= 13 && data[2] == 0x90) {
      ByteData bd = ByteData.sublistView(Uint8List.fromList(data));

      int vRaw = bd.getUint16(4, Endian.big);
      int cRaw = bd.getInt16(6, Endian.big);
      int capRaw = bd.getUint16(8, Endian.big);
      int socRaw = bd.getUint16(10, Endian.big);

      setState(() {
        voltage = vRaw / 10.0;
        current = cRaw / 10.0;
        capacity = capRaw / 1000.0;
        soc = socRaw / 10.0;
      });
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
                    title: Text(result.device.name.isNotEmpty
                        ? result.device.name
                        : 'Unknown Device'),
                    subtitle: Text(result.device.remoteId.toString()),
                    trailing: ElevatedButton(
                      onPressed: () => _connectToDevice(result.device),
                      child: const Text('Connect'),
                    ),
                  );
                },
              ),
            ),
            ElevatedButton(
              onPressed: _device != null ? _sendRead90 : null,
              child: const Text("Request 0x90 Frame"),
            ),
            const SizedBox(height: 20),
            Text("Voltage: ${voltage.toStringAsFixed(2)} V"),
            Text("Current: ${current.toStringAsFixed(2)} A"),
            Text("Capacity: ${capacity.toStringAsFixed(2)} Ah"),
            Text("SOC: ${soc.toStringAsFixed(1)} %"),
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
