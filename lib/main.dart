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
      theme: ThemeData(
        primarySwatch: Colors.blue,
        useMaterial3: true,
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFF1E88E5),
          brightness: Brightness.dark,
        ),
        scaffoldBackgroundColor: const Color(0xFF0A0E21),
      ),
      home: const BmsHome(),
    );
  }
}

class BmsHome extends StatefulWidget {
  const BmsHome({super.key});

  @override
  State<BmsHome> createState() => _BmsHomeState();
}

class _BmsHomeState extends State<BmsHome> with TickerProviderStateMixin {
  BluetoothDevice? _device;
  BluetoothCharacteristic? _txChar;
  BluetoothCharacteristic? _rxChar;
  List<ScanResult> _scanResults = [];
  bool _isScanning = false;
  bool _isConnected = false;

  double voltage = 0;
  double current = 0;
  double capacity = 0;
  double soc = 0;
  double remainingCapacity = 0;
  double temperature = 0;
  List<int> lastFrame = [];

  // FET Control states
  bool dischargeFetState = false;
  bool chargeFetState = false;

  Timer? _pollTimer;
  late AnimationController _pulseController;
  late AnimationController _dataController;

  @override
  void initState() {
    super.initState();
    _pulseController = AnimationController(
      duration: const Duration(seconds: 2),
      vsync: this,
    )..repeat();
    _dataController = AnimationController(
      duration: const Duration(milliseconds: 500),
      vsync: this,
    );

    _requestPermissions();
    FlutterBluePlus.isScanning.listen((isScanning) {
      setState(() {
        _isScanning = isScanning;
      });
    });
  }

  @override
  void dispose() {
    _pulseController.dispose();
    _dataController.dispose();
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
            _rxChar!.lastValueStream.listen(_onData);
          }
          if (c.uuid.toString().toLowerCase().contains("fff2")) {
            _txChar = c;
          }
        }
      }
    }

    _startPolling();
    setState(() {
      _isConnected = true;
    });
    _dataController.forward();
  }

  Future<void> _setChargeFET(bool enable) async {
    if (_txChar != null) {
      List<int> cmd = [
        0xA5,
        0x40,
        0xDA,
        0x08,
        enable ? 0x01 : 0x00,
        0x00,
        0x00,
        0x00,
        0x00,
        0x00,
        0x00,
        0x00,
        0x00,
      ];

      int checksum = 0;
      for (int i = 0; i < 12; i++) {
        checksum += cmd[i];
      }
      cmd[12] = checksum & 0xFF;

      print('Sending Charge FET command: ${enable ? "ON" : "OFF"}');
      print(
        'Command: ${cmd.map((b) => b.toRadixString(16).padLeft(2, '0')).join(' ')}',
      );

      await _txChar!.write(cmd, withoutResponse: false);

      // Wait longer for BMS to process and send back response
      await Future.delayed(const Duration(milliseconds: 1000));

      // Force refresh the FET status
      await _sendRead93();
    }
  }

  Future<void> _setDischargeFET(bool enable) async {
    if (_txChar != null) {
      List<int> cmd = [
        0xA5,
        0x40,
        0xD9,
        0x08,
        enable ? 0x01 : 0x00,
        0x00,
        0x00,
        0x00,
        0x00,
        0x00,
        0x00,
        0x00,
        0x00,
      ];

      int checksum = 0;
      for (int i = 0; i < 12; i++) {
        checksum += cmd[i];
      }
      cmd[12] = checksum & 0xFF;

      print('Sending Discharge FET command: ${enable ? "ON" : "OFF"}');
      print(
        'Command: ${cmd.map((b) => b.toRadixString(16).padLeft(2, '0')).join(' ')}',
      );

      await _txChar!.write(cmd, withoutResponse: false);

      // Wait longer for BMS to process and send back response
      await Future.delayed(const Duration(milliseconds: 1000));

      // Force refresh the FET status
      await _sendRead93();
    }
  }

  void _startPolling() {
    _pollTimer?.cancel();
    _pollTimer = Timer.periodic(const Duration(seconds: 2), (timer) async {
      await _sendRead90();
      await Future.delayed(const Duration(milliseconds: 200));
      await _sendRead93(); // Get FET states
      await Future.delayed(const Duration(milliseconds: 200));
      await _sendRead94();
      await Future.delayed(const Duration(milliseconds: 200));
      await _sendRead96();
    });
  }

  void _onData(List<int> data) {
    setState(() {
      lastFrame = data;
    });

    print(
      'Received data: ${data.map((b) => b.toRadixString(16).padLeft(2, '0')).join(' ')}',
    );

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

      if (data[2] == 0x93) {
        // Parse 0x93 response for FET states
        print('FET Status - Charge: ${data[5]}, Discharge: ${data[6]}');
        setState(() {
          chargeFetState = data[5] == 1;
          dischargeFetState = data[6] == 1;
        });
      }

      // Handle FET control responses
      if (data[2] == 0xDA || data[2] == 0xD9) {
        print(
          'FET Control Response: ${data.map((b) => b.toRadixString(16).padLeft(2, '0')).join(' ')}',
        );
        // Force refresh FET status after control command
        Future.delayed(const Duration(milliseconds: 200), () async {
          await _sendRead93();
        });
      }

      if (data[2] == 0x94) {
        int remCapRaw = bd.getUint16(4, Endian.big);
        setState(() {
          remainingCapacity = remCapRaw / 1000.0;
        });
      }

      if (data[2] == 0x96) {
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

  Future<void> _sendRead93() async {
    // Get discharge/charge MOS status
    if (_txChar != null) {
      List<int> cmd = [
        0xA5,
        0x40,
        0x93,
        0x08,
        0x00,
        0x00,
        0x00,
        0x00,
        0x00,
        0x00,
        0x00,
        0x00,
        0x80, // Checksum for 0x93 command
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

  Future<void> _sendRead96() async {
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
        0x83,
      ];
      await _txChar!.write(cmd, withoutResponse: false);
    }
  }

  Widget _buildControlCard({
    required String title,
    required String subtitle,
    required IconData icon,
    required Color color,
    required bool isEnabled,
    required VoidCallback onToggle,
  }) {
    return Container(
      margin: const EdgeInsets.symmetric(vertical: 8),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          colors: [color.withOpacity(0.1), color.withOpacity(0.05)],
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
        ),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: color.withOpacity(0.3)),
      ),
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Row(
          children: [
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: color.withOpacity(0.2),
                borderRadius: BorderRadius.circular(12),
              ),
              child: Icon(icon, color: color, size: 24),
            ),
            const SizedBox(width: 16),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: const TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.bold,
                      color: Colors.white,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    subtitle,
                    style: const TextStyle(fontSize: 12, color: Colors.white60),
                  ),
                ],
              ),
            ),
            AnimatedContainer(
              duration: const Duration(milliseconds: 300),
              width: 60,
              height: 32,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(16),
                color: isEnabled ? color : Colors.grey.withOpacity(0.3),
              ),
              child: Stack(
                children: [
                  AnimatedPositioned(
                    duration: const Duration(milliseconds: 300),
                    curve: Curves.easeInOut,
                    left: isEnabled ? 28 : 2,
                    top: 2,
                    child: Container(
                      width: 28,
                      height: 28,
                      decoration: const BoxDecoration(
                        shape: BoxShape.circle,
                        color: Colors.white,
                      ),
                      child: Icon(
                        isEnabled ? Icons.check : Icons.close,
                        size: 16,
                        color: isEnabled ? color : Colors.grey,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildMetricCard({
    required String title,
    required String value,
    required String unit,
    required IconData icon,
    required Color color,
    double? percentage,
  }) {
    return Container(
      margin: const EdgeInsets.symmetric(vertical: 8),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          colors: [color.withOpacity(0.1), color.withOpacity(0.05)],
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
        ),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: color.withOpacity(0.3)),
      ),
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: color.withOpacity(0.2),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Icon(icon, color: color, size: 24),
                ),
                const SizedBox(width: 16),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        style: const TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w500,
                          color: Colors.white70,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.baseline,
                        textBaseline: TextBaseline.alphabetic,
                        children: [
                          Text(
                            value,
                            style: const TextStyle(
                              fontSize: 28,
                              fontWeight: FontWeight.bold,
                              color: Colors.white,
                            ),
                          ),
                          const SizedBox(width: 4),
                          Text(
                            unit,
                            style: TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.w500,
                              color: Colors.white70,
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ],
            ),
            if (percentage != null) ...[
              const SizedBox(height: 16),
              ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: LinearProgressIndicator(
                  value: percentage / 100,
                  backgroundColor: Colors.white10,
                  valueColor: AlwaysStoppedAnimation<Color>(color),
                  minHeight: 8,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildConnectionStatus() {
    return AnimatedBuilder(
      animation: _pulseController,
      builder: (context, child) {
        return Container(
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
          decoration: BoxDecoration(
            gradient: LinearGradient(
              colors: _isConnected
                  ? [
                      Colors.green.withOpacity(0.2),
                      Colors.green.withOpacity(0.1),
                    ]
                  : [
                      Colors.orange.withOpacity(0.2),
                      Colors.orange.withOpacity(0.1),
                    ],
            ),
            borderRadius: BorderRadius.circular(25),
            border: Border.all(
              color: _isConnected
                  ? Colors.green.withOpacity(0.5)
                  : Colors.orange.withOpacity(0.5),
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 12,
                height: 12,
                decoration: BoxDecoration(
                  color: _isConnected ? Colors.green : Colors.orange,
                  borderRadius: BorderRadius.circular(6),
                  boxShadow: [
                    BoxShadow(
                      color: (_isConnected ? Colors.green : Colors.orange)
                          .withOpacity(0.5 + 0.3 * _pulseController.value),
                      blurRadius: 8,
                      spreadRadius: 2,
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 12),
              Text(
                _isConnected
                    ? 'Connected to ${_device?.name ?? "Device"}'
                    : 'Not Connected',
                style: TextStyle(
                  color: _isConnected ? Colors.green : Colors.orange,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Container(
        decoration: const BoxDecoration(
          gradient: LinearGradient(
            colors: [Color(0xFF0A0E21), Color(0xFF1A1B3A)],
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
          ),
        ),
        child: SafeArea(
          child: Padding(
            padding: const EdgeInsets.all(20.0),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // Header
                Row(
                  children: [
                    Container(
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        gradient: const LinearGradient(
                          colors: [Color(0xFF1E88E5), Color(0xFF42A5F5)],
                        ),
                        borderRadius: BorderRadius.circular(16),
                      ),
                      child: const Icon(
                        Icons.battery_charging_full,
                        color: Colors.white,
                        size: 28,
                      ),
                    ),
                    const SizedBox(width: 16),
                    const Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'Daly BMS',
                            style: TextStyle(
                              fontSize: 28,
                              fontWeight: FontWeight.bold,
                              color: Colors.white,
                            ),
                          ),
                          Text(
                            'Battery Management System',
                            style: TextStyle(
                              fontSize: 14,
                              color: Colors.white60,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 24),

                // Connection Status
                Center(child: _buildConnectionStatus()),
                const SizedBox(height: 24),

                // Scan Button
                if (!_isConnected)
                  Container(
                    width: double.infinity,
                    height: 56,
                    margin: const EdgeInsets.only(bottom: 16),
                    child: ElevatedButton(
                      onPressed: _scanForDevices,
                      style: ElevatedButton.styleFrom(
                        backgroundColor: const Color(0xFF1E88E5),
                        foregroundColor: Colors.white,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(16),
                        ),
                        elevation: 0,
                      ),
                      child: _isScanning
                          ? Row(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                SizedBox(
                                  width: 20,
                                  height: 20,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                    valueColor: AlwaysStoppedAnimation<Color>(
                                      Colors.white,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 12),
                                const Text(
                                  "Scanning...",
                                  style: TextStyle(fontSize: 16),
                                ),
                              ],
                            )
                          : Row(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                const Icon(Icons.bluetooth_searching),
                                const SizedBox(width: 8),
                                const Text(
                                  "Scan for Devices",
                                  style: TextStyle(fontSize: 16),
                                ),
                              ],
                            ),
                    ),
                  ),

                // Device List or Metrics
                Expanded(
                  child: _isConnected
                      ? FadeTransition(
                          opacity: _dataController,
                          child: SingleChildScrollView(
                            child: Column(
                              children: [
                                // FET Control Section
                                Container(
                                  width: double.infinity,
                                  margin: const EdgeInsets.only(bottom: 24),
                                  padding: const EdgeInsets.all(20),
                                  decoration: BoxDecoration(
                                    gradient: LinearGradient(
                                      colors: [
                                        const Color(
                                          0xFF1E88E5,
                                        ).withOpacity(0.1),
                                        const Color(
                                          0xFF1E88E5,
                                        ).withOpacity(0.05),
                                      ],
                                      begin: Alignment.topLeft,
                                      end: Alignment.bottomRight,
                                    ),
                                    borderRadius: BorderRadius.circular(20),
                                    border: Border.all(
                                      color: const Color(
                                        0xFF1E88E5,
                                      ).withOpacity(0.3),
                                    ),
                                  ),
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Row(
                                        children: [
                                          Container(
                                            padding: const EdgeInsets.all(8),
                                            decoration: BoxDecoration(
                                              color: const Color(
                                                0xFF1E88E5,
                                              ).withOpacity(0.2),
                                              borderRadius:
                                                  BorderRadius.circular(8),
                                            ),
                                            child: const Icon(
                                              Icons.settings_power,
                                              color: Color(0xFF1E88E5),
                                              size: 20,
                                            ),
                                          ),
                                          const SizedBox(width: 12),
                                          const Text(
                                            'FET Controls',
                                            style: TextStyle(
                                              fontSize: 18,
                                              fontWeight: FontWeight.bold,
                                              color: Colors.white,
                                            ),
                                          ),
                                        ],
                                      ),
                                      const SizedBox(height: 16),
                                      GestureDetector(
                                        onTap: () =>
                                            _setChargeFET(!chargeFetState),
                                        child: _buildControlCard(
                                          title: 'Charge FET',
                                          subtitle: chargeFetState
                                              ? 'Charging Enabled'
                                              : 'Charging Disabled',
                                          icon: Icons.battery_charging_full,
                                          color: const Color(0xFF66BB6A),
                                          isEnabled: chargeFetState,
                                          onToggle: () {},
                                        ),
                                      ),
                                      GestureDetector(
                                        onTap: () => _setDischargeFET(
                                          !dischargeFetState,
                                        ),
                                        child: _buildControlCard(
                                          title: 'Discharge FET',
                                          subtitle: dischargeFetState
                                              ? 'Discharge Enabled'
                                              : 'Discharge Disabled',
                                          icon: Icons.power,
                                          color: const Color(0xFFEF5350),
                                          isEnabled: dischargeFetState,
                                          onToggle: () {},
                                        ),
                                      ),
                                    ],
                                  ),
                                ),

                                // Metrics Section
                                _buildMetricCard(
                                  title: "State of Charge",
                                  value: soc.toStringAsFixed(1),
                                  unit: "%",
                                  icon: Icons.battery_std,
                                  color: _getSocColor(soc),
                                  percentage: soc,
                                ),
                                _buildMetricCard(
                                  title: "Voltage",
                                  value: voltage.toStringAsFixed(2),
                                  unit: "V",
                                  icon: Icons.electrical_services,
                                  color: const Color(0xFF42A5F5),
                                ),
                                _buildMetricCard(
                                  title: "Current",
                                  value: current.toStringAsFixed(2),
                                  unit: "A",
                                  icon: Icons.flash_on,
                                  color: current >= 0
                                      ? const Color(0xFF66BB6A)
                                      : const Color(0xFFEF5350),
                                ),
                                _buildMetricCard(
                                  title: "Temperature",
                                  value: temperature.toStringAsFixed(1),
                                  unit: "°C",
                                  icon: Icons.thermostat,
                                  color: _getTemperatureColor(temperature),
                                ),
                                _buildMetricCard(
                                  title: "Remaining Capacity",
                                  value: remainingCapacity.toStringAsFixed(3),
                                  unit: "Ah",
                                  icon: Icons.battery_3_bar,
                                  color: const Color(0xFFAB47BC),
                                ),
                              ],
                            ),
                          ),
                        )
                      : ListView.builder(
                          itemCount: _scanResults.length,
                          itemBuilder: (context, index) {
                            final result = _scanResults[index];
                            return Container(
                              margin: const EdgeInsets.only(bottom: 12),
                              decoration: BoxDecoration(
                                color: Colors.white.withOpacity(0.05),
                                borderRadius: BorderRadius.circular(16),
                                border: Border.all(
                                  color: Colors.white.withOpacity(0.1),
                                ),
                              ),
                              child: ListTile(
                                contentPadding: const EdgeInsets.all(16),
                                leading: Container(
                                  padding: const EdgeInsets.all(8),
                                  decoration: BoxDecoration(
                                    color: const Color(
                                      0xFF1E88E5,
                                    ).withOpacity(0.2),
                                    borderRadius: BorderRadius.circular(8),
                                  ),
                                  child: const Icon(
                                    Icons.bluetooth,
                                    color: Color(0xFF1E88E5),
                                  ),
                                ),
                                title: Text(
                                  result.device.name.isNotEmpty
                                      ? result.device.name
                                      : 'Unknown Device',
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                subtitle: Text(
                                  result.device.remoteId.toString(),
                                  style: const TextStyle(color: Colors.white60),
                                ),
                                trailing: ElevatedButton(
                                  onPressed: () =>
                                      _connectToDevice(result.device),
                                  style: ElevatedButton.styleFrom(
                                    backgroundColor: const Color(0xFF1E88E5),
                                    foregroundColor: Colors.white,
                                    shape: RoundedRectangleBorder(
                                      borderRadius: BorderRadius.circular(12),
                                    ),
                                  ),
                                  child: const Text('Connect'),
                                ),
                              ),
                            );
                          },
                        ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Color _getSocColor(double soc) {
    if (soc > 60) return const Color(0xFF66BB6A);
    if (soc > 30) return const Color(0xFFFFB74D);
    return const Color(0xFFEF5350);
  }

  Color _getTemperatureColor(double temp) {
    if (temp < 10) return const Color(0xFF42A5F5);
    if (temp > 40) return const Color(0xFFEF5350);
    return const Color(0xFF66BB6A);
  }
}
