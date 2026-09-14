import 'dart:io';
import 'dart:math';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:shelf/shelf.dart' as shelf;
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:shelf_multipart/shelf_multipart.dart' as shelf_multipart;
import 'package:toastification/toastification.dart';
import 'package:path/path.dart' as path;
import 'package:downloadsfolder/downloadsfolder.dart';
import 'package:http/http.dart';
import 'package:mime/mime.dart';
import 'package:mdns_dart/mdns_dart.dart';

// --
// Status funzionalità per piattaforma:
// - ANDROID: funzionante
// - IOS/WINDOWS/MACOS: non testato
// - LINUX: usa xdg-user-dirs per ottenere la cartella Download
// - WEB: non funziona e non supportato (incompatibile)
// --
// Tra parentesi ci sono le libreria utilizzate per implementare le funzionalità descritte.
// --
// Applicatione che consente di inviare file tra dispositivi sulla stessa rete locale.
// --
// Per il server utilizza un server HTTP (shelf + shelf_multipart) e lo pubblica nel DNS locale con mDNS (mdns_dart).
//  I file sono salvati nella cartella Download (downloadsfolder) dentro ad una sottocartella (path)
// --
// Per la ricezione quando viene ricaricata la lista dei server controlla quali istanze di servizio sono disponibili tramite mDNS e le mostra all'utente.
//  L'utente può selezionare un server e i file da inviare tramite file picker (file_picker) e vederli in una lista con anteprima per le immagini (mime) e icona per gli altri file.
//  Successivamente l'utente può inviare i file selezionati con http (http), prima verificando la raggiungibilità del server con una richiesta HEAD e poi inviando i file con una richiesta POST multipart/form-data.
// --
// Tutto con notifiche toast (toastification) per informare l'utente dello stato dell'applicazione.
// --

const String mdnsServiceType = '_file_sender._tcp';

void main() {
  runApp(const FileSender());
}

class FileSender extends StatefulWidget {
  const FileSender({super.key});

  @override
  State<FileSender> createState() => FileSenderState();
}

class FileSenderState extends State<FileSender> {
  String? serverInstance;

  @override
  Widget build(BuildContext context) {
    return ToastificationWrapper(
      child: MaterialApp(
        title: 'File Sender',
        debugShowCheckedModeBanner: false,
        home: Scaffold(
          appBar: AppBar(
            title: const Text(
              'File Sender',
              style: TextStyle(fontSize: 32, fontWeight: .bold),
            ),
            centerTitle: true,
          ),
          body: SingleChildScrollView(
            child: Column(
              spacing: 20,
              children: [
                Divider(color: Colors.grey, thickness: 1.0),
                LocalServerWidget(
                  onServerIstanceChanged: (serverInstance) {
                    setState(() {
                      this.serverInstance = serverInstance;
                    });
                  },
                ),
                Divider(color: Colors.grey, thickness: 1.0),
                SendFilesWidget(serverInstance: serverInstance),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class LocalServerWidget extends StatefulWidget {
  const LocalServerWidget({super.key, required this.onServerIstanceChanged});

  final Function(String? serverInstance) onServerIstanceChanged;

  @override
  State<StatefulWidget> createState() => LocalServerState();
}

class LocalServerState extends State<LocalServerWidget> {
  bool serverRunning = false;
  HttpServer? httpServer;
  MDNSServer? mdnsServer;
  MDNSService? mdnsService;

  Future<shelf.Response> _httpHandler(shelf.Request request) async {
    // Usato per il controllo di connessione da parte del client prima di inviare i file
    if (request.method == "HEAD") {
      return shelf.Response.ok('OK');
    }

    final form = request.formData();

    if (form == null) {
      return shelf.Response.badRequest(body: 'Not a valid multipart request');
    }

    await for (final formData in form.formData) {
      final part = formData.part;
      final filename = formData.filename;

      if (filename == null) {
        return shelf.Response.badRequest(
          body: 'No filename found in the request',
        );
      }

      final baseDir = await getDownloadDirectory();
      final saveFolder = Directory(path.join(baseDir.path, 'File Sender'));

      if (!await saveFolder.exists()) {
        await saveFolder.create(recursive: true);
      }

      final targetFile = await _getUniqueFile(saveFolder, filename);

      final remoteAddress =
          (request.context['shelf.io.connection_info'] as HttpConnectionInfo?)
              ?.remoteAddress
              .address;

      final toast = toastification.show(
        type: ToastificationType.info,
        title: const Text('Downloading received file'),
        description: Text('Downloading $filename from $remoteAddress'),
        alignment: Alignment.bottomCenter,
        style: ToastificationStyle.flatColored,
      );

      final safePart = part.timeout(Duration(seconds: 1)).handleError((
        error,
      ) async {
        toastification.dismiss(toast);
        _showError(
          'File download error',
          'An error occurred while downloading the file: $error',
        );

        if (await targetFile.exists()) {
          await targetFile.delete();
        }
      });

      await safePart.pipe(targetFile.openWrite());

      toastification.dismiss(toast);
      toastification.show(
        title: const Text('File Received!'),
        description: Text(
          '$filename has been saved to your device in "File Sender/${path.basename(targetFile.path)}" in your Downloads folder.',
        ),
        autoCloseDuration: const Duration(seconds: 5),
        alignment: Alignment.bottomCenter,
        style: ToastificationStyle.flatColored,
        closeOnClick: true,
        pauseOnHover: true,
      );
    }

    return shelf.Response.ok('File received successfully');
  }

  void startServer() async {
    var handler = const shelf.Pipeline().addHandler(_httpHandler);
    var httpServer = await shelf_io.serve(handler, InternetAddress.anyIPv4, 0);

    final interfaces = await NetworkInterface.list(
      type: InternetAddressType.IPv4,
    );
    final addresses = interfaces
        .map((interface) => interface.addresses)
        .expand((x) => x)
        .toList();

    final name = _generateFriendlyDeviceName();

    final service = await MDNSService.create(
      instance: "${Platform.operatingSystem}-$name",
      service: mdnsServiceType,
      port: httpServer.port,
      ips: addresses,
      hostName: '$name.local',
    );

    widget.onServerIstanceChanged(service.instance);

    setState(() {
      serverRunning = true;
      this.httpServer = httpServer;
      mdnsService = service;
      mdnsServer = MDNSServer(MDNSServerConfig(zone: service));
    });

    await mdnsServer!.start();
  }

  void stopServer() async {
    await httpServer?.close();
    await mdnsServer?.stop();

    widget.onServerIstanceChanged(null);

    setState(() {
      httpServer = null;
      mdnsServer = null;
      mdnsServer = null;
      serverRunning = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        Text(
          'Local Server',
          style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold),
        ),
        serverRunning
            ? Column(
                spacing: 5,
                children: [
                  Padding(
                    padding: const EdgeInsets.all(8.0),
                    child: Row(
                      mainAxisAlignment: .center,
                      children: [
                        Icon(Icons.circle, color: Colors.green),
                        Expanded(
                          child: Text(
                            'Server currently running on port: ${httpServer!.port}\nAdvertised as: ${mdnsService!.instance}',
                            style: TextStyle(fontSize: 18),
                            textAlign: .center,
                          ),
                        ),
                      ],
                    ),
                  ),
                  ElevatedButton(
                    onPressed: stopServer,
                    child: Text('Stop Server', style: TextStyle(fontSize: 18)),
                  ),
                ],
              )
            : Column(
                spacing: 5,
                children: [
                  Padding(
                    padding: const EdgeInsets.all(8.0),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      spacing: 10,
                      children: [
                        Icon(Icons.circle, color: Colors.red),
                        Text(
                          'Server currently stopped',
                          style: TextStyle(fontSize: 18),
                        ),
                      ],
                    ),
                  ),
                  ElevatedButton(
                    onPressed: startServer,
                    child: Text('Start Server', style: TextStyle(fontSize: 18)),
                  ),
                ],
              ),
      ],
    );
  }
}

class SendFilesWidget extends StatefulWidget {
  const SendFilesWidget({super.key, required this.serverInstance});

  final String? serverInstance;

  @override
  State<StatefulWidget> createState() => SendFilesState();
}

class SendFilesState extends State<SendFilesWidget> {
  List<SendFile> files = [];
  List<ServiceEntry> discoveredServers = [];
  bool disableButtons = false;

  Future<void> addFiles() async {
    setState(() {
      disableButtons = true;
    });

    var result = await FilePicker.pickFiles();

    if (result.isEmpty) {
      _showError(
        'No files selected',
        'Please select at least one file to send.',
      );
      setState(() {
        disableButtons = false;
      });
      return;
    }

    List<SendFile> pickedFiles = [];
    for (final file in result) {
      var path = file.path;
      var size = await file.length();

      if (path == null || size == null) {
        _showError(
          'File error',
          'An error occurred while processing the file: ${file.name}. Please try again.',
        );
        continue;
      }

      pickedFiles.add(SendFile(name: file.name, path: path, size: size));
    }

    setState(() {
      files.addAll(pickedFiles);
    });

    toastification.show(
      type: ToastificationType.info,
      title: const Text('Files Added'),
      description: Text(
        '${result.length} files have been added and are ready to be sent.',
      ),
      autoCloseDuration: const Duration(seconds: 5),
      alignment: Alignment.bottomCenter,
      style: ToastificationStyle.flatColored,
      closeOnClick: true,
      pauseOnHover: true,
    );
    setState(() {
      disableButtons = false;
    });
  }

  Future<void> sendFiles(ServiceEntry serviceEntry) async {
    if (files.isEmpty || disableButtons) {
      _showError(
        'No files selected',
        'Please select at least one file to send.',
      );
      return;
    }

    setState(() {
      disableButtons = true;
    });

    final toast = toastification.show(
      type: ToastificationType.info,
      title: const Text('Sending files'),
      description: Text('Sending ${files.length} files to the server...'),
      alignment: Alignment.bottomCenter,
      style: ToastificationStyle.flatColored,
    );

    InternetAddress? reachableAddress;

    // Since we advertise all interface addresses, we need to check which one is reachable by the client.
    for (final address in serviceEntry.addrsV4 ?? <InternetAddress>[]) {
      try {
        final uri = Uri.parse('http://${address.address}:${serviceEntry.port}');
        final response = await head(uri).timeout(Duration(seconds: 1));
        if (response.statusCode == 200) {
          reachableAddress = address;
          break;
        }
      } catch (_) {
        // Ignore errors and continue checking other addresses
      }
    }

    if (reachableAddress == null) {
      toastification.dismiss(toast);
      _showError(
        'No reachable server',
        'Could not reach the server at ${serviceEntry.host}:${serviceEntry.port}. Please check your network connection and try again.',
      );
      setState(() {
        disableButtons = false;
      });
      return;
    }

    final request = MultipartRequest(
      'POST',
      Uri.parse('http://${reachableAddress.address}:${serviceEntry.port}'),
    );

    for (int i = 0; i < files.length; i++) {
      request.files.add(
        await MultipartFile.fromPath("file[$i]", files[i].path),
      );
    }

    final streamedResponse = await request.send();

    toastification.dismiss(toast);

    if (streamedResponse.statusCode == 200) {
      toastification.show(
        title: const Text('Files Sent!'),
        description: Text(
          'Your files have been sent successfully to the server.',
        ),
        autoCloseDuration: const Duration(seconds: 5),
        alignment: Alignment.bottomCenter,
        style: ToastificationStyle.flatColored,
        closeOnClick: true,
        pauseOnHover: true,
      );

      setState(() {
        files.clear();
      });
    } else {
      _showError(
        'File sending error',
        'An error occurred while sending the files. Status code: ${streamedResponse.statusCode}',
      );
    }

    setState(() {
      disableButtons = false;
    });
  }

  Future<void> refreshServers() async {
    final toast = toastification.show(
      type: ToastificationType.info,
      title: const Text('Refreshing servers'),
      description: Text('Searching for available servers...'),
      alignment: Alignment.bottomCenter,
      style: ToastificationStyle.flatColored,
    );

    final results = await MDNSClient.discover(
      mdnsServiceType,
      timeout: Duration(seconds: 5),
    );

    // Filtra il server locale
    final filteredResults = results.where((result) {
      return result.name != "${widget.serverInstance}.$mdnsServiceType.local";
    }).toList();

    toastification.dismiss(toast);
    toastification.show(
      title: const Text('Servers refreshed'),
      description: Text(
        'Found ${filteredResults.length} servers on the network.',
      ),
      autoCloseDuration: const Duration(seconds: 5),
      alignment: Alignment.bottomCenter,
      style: ToastificationStyle.flatColored,
      closeOnClick: true,
      pauseOnHover: true,
    );

    setState(() {
      discoveredServers = filteredResults;
    });
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        Text(
          'Send Files',
          style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold),
        ),
        Padding(
          padding: const EdgeInsets.all(8.0),
          child: Column(
            children: [
              Text(
                'Select the server to which send the files:',
                style: TextStyle(fontSize: 18),
              ),
              Row(
                mainAxisAlignment: MainAxisAlignment.start,
                children: [
                  IconButton(
                    onPressed: refreshServers,
                    icon: Icon(Icons.refresh),
                  ),
                  Expanded(
                    child: SizedBox(
                      height: 150,
                      child: ListView.builder(
                        physics: ClampingScrollPhysics(),
                        shrinkWrap: true,
                        scrollDirection: Axis.horizontal,
                        itemCount: discoveredServers.length,
                        itemBuilder: (context, index) {
                          final server = discoveredServers[index];
                          final name = server.name.replaceAll(
                            RegExp('.$mdnsServiceType.local\$'),
                            '',
                          );

                          return Padding(
                            padding: const EdgeInsets.all(8.0),
                            child: Card(
                              elevation: 4,
                              child: InkWell(
                                onTap: () => sendFiles(server),
                                child: Container(
                                  padding: const EdgeInsets.all(16.0),
                                  child: Column(
                                    mainAxisAlignment: MainAxisAlignment.center,
                                    children: [
                                      Icon(
                                        name.startsWith(
                                              RegExp(
                                                r"android|ios|iphone|ipad",
                                                caseSensitive: false,
                                              ),
                                            )
                                            ? Icons.smartphone
                                            : Icons.computer,
                                        size: 32,
                                      ),
                                      SizedBox(height: 8),
                                      Text(
                                        name,
                                        style: TextStyle(
                                          fontWeight: FontWeight.bold,
                                        ),
                                        textAlign: TextAlign.center,
                                      ),
                                      SizedBox(height: 4),
                                      Text(
                                        '${server.host}:${server.port}',
                                        style: TextStyle(fontSize: 12),
                                        textAlign: TextAlign.center,
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.all(8.0),
          child: Column(
            spacing: 10,
            children: [
              Text(
                'Select files to send to the server:',
                style: TextStyle(fontSize: 18),
              ),
              ElevatedButton.icon(
                onPressed: disableButtons ? null : addFiles,
                icon: Icon(Icons.upload_file),
                label: Text('Add files', style: TextStyle(fontSize: 18)),
              ),
              ListView.builder(
                shrinkWrap: true,
                itemCount: files.length,
                itemBuilder: (context, index) {
                  final file = files[index];
                  final mimeType = lookupMimeType(file.path);

                  if (mimeType != null && mimeType.startsWith("image/")) {
                    return ListTile(
                      leading: Image.file(
                        File(file.path),
                        width: 50,
                        height: 50,
                        fit: BoxFit.cover,
                      ),
                      title: Text(file.name),
                      subtitle: Text(_formatFileSize(file.size)),
                      trailing: IconButton(
                        icon: Icon(Icons.delete),
                        onPressed: () {
                          setState(() {
                            files.removeAt(index);
                          });
                        },
                      ),
                    );
                  }

                  return ListTile(
                    leading: SizedBox(
                      width: 50,
                      height: 50,
                      child: Icon(Icons.insert_drive_file),
                    ),
                    title: Text(file.name),
                    subtitle: Text(_formatFileSize(file.size)),
                    trailing: IconButton(
                      icon: Icon(Icons.delete),
                      onPressed: () {
                        setState(() {
                          files.removeAt(index);
                        });
                      },
                    ),
                  );
                },
              ),
            ],
          ),
        ),
      ],
    );
  }
}

void _showError(String title, String message) {
  toastification.show(
    type: ToastificationType.error,
    title: Text(title),
    description: Text(message),
    autoCloseDuration: const Duration(seconds: 5),
    alignment: Alignment.bottomCenter,
    style: ToastificationStyle.flatColored,
    closeOnClick: true,
    pauseOnHover: true,
  );
}

String _generateFriendlyDeviceName() {
  final random = Random();

  const adjectives = [
    'Swift',
    'Neon',
    'Cosmic',
    'Solar',
    'Lunar',
    'Quantum',
    'Pixel',
    'Sonic',
    'Amber',
    'Silver',
    'Golden',
    'Shadow',
    'Bright',
    'Rusty',
    'Wild',
    'Mild',
    'Clever',
    'Happy',
    'Flying',
    'Dancing',
    'Frozen',
    'Fiery',
    'Stellar',
    'Lost',
    'Calm',
    'Brave',
    'Bold',
    'Shy',
    'Silent',
    'Loud',
    'Swift',
    'Smooth',
    'Crisp',
    'Magic',
    'Mystic',
    'Hidden',
    'Giant',
    'Tiny',
    'Copper',
    'Cobalt',
    'Indigo',
    'Violet',
    'Emerald',
    'Ruby',
    'Amber',
    'Jade',
    'Onyx',
    'Quartz',
  ];

  const nouns = [
    'Dolphin',
    'Falcon',
    'Wizard',
    'Knight',
    'Phoenix',
    'Cyborg',
    'Rover',
    'Scout',
    'Matrix',
    'Beacon',
    'Pulse',
    'Vector',
    'Orbit',
    'Vortex',
    'Spark',
    'Flame',
    'Shadow',
    'Ghost',
    'Echo',
    'Nova',
    'Nebula',
    'Galaxy',
    'Meteor',
    'Comet',
    'Panda',
    'Koala',
    'Tiger',
    'Eagle',
    'Hawk',
    'Fox',
    'Wolf',
    'Badger',
    'Griffin',
    'Titan',
    'Atlas',
    'Apollo',
    'Zeus',
    'Odin',
    'Thor',
    'Loki',
    'Ranger',
    'Hunter',
    'Seeker',
    'Voyager',
    'Tracker',
    'Anchor',
    'Compass',
    'Shield',
  ];

  final adjective = adjectives[random.nextInt(adjectives.length)];
  final noun = nouns[random.nextInt(nouns.length)];

  final suffix = random.nextInt(900) + 100;

  return '$adjective-$noun-$suffix';
}

Future<File> _getUniqueFile(Directory directory, String filename) async {
  final extension = path.extension(filename);
  final baseName = path.basenameWithoutExtension(filename);

  String fullPath = path.join(directory.path, filename);
  File file = File(fullPath);

  int counter = 1;

  while (await file.exists()) {
    final newFilename = '$baseName ($counter)$extension';
    fullPath = path.join(directory.path, newFilename);
    file = File(fullPath);
    counter++;
  }

  return file;
}

String _formatFileSize(int bytes) {
  const units = ['B', 'KB', 'MB', 'GB', 'TB'];
  double size = bytes.toDouble();
  int unitIndex = 0;

  while (size >= 1024 && unitIndex < units.length - 1) {
    size /= 1024;
    unitIndex++;
  }

  return '${size.toStringAsFixed(size >= 10 || unitIndex == 0 ? 0 : 2)} ${units[unitIndex]}';
}

class SendFile {
  final String name;
  final String path;
  final int size;

  SendFile({required this.name, required this.path, required this.size});
}
