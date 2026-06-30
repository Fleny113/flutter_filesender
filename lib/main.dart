import 'dart:io';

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

void main() {
  runApp(const FileSender());
}

class FileSender extends StatelessWidget {
  const FileSender({super.key});

  @override
  Widget build(BuildContext context) {
    return ToastificationWrapper(
      child: MaterialApp(
        title: 'File Sender',
        debugShowCheckedModeBanner: false,
        home: Scaffold(
          appBar: AppBar(title: const Text('File Sender'), centerTitle: true),
          body: Column(
            children: [
              LocalServerWidget(),
              Divider(color: Colors.grey, thickness: 1.0),
              SendFilesWidget(),
            ],
          ),
        ),
      ),
    );
  }
}

class LocalServerWidget extends StatefulWidget {
  const LocalServerWidget({super.key});

  @override
  State<StatefulWidget> createState() => LocalServerState();
}

class LocalServerState extends State<LocalServerWidget> {
  int currentState = 0; // 0: stopped, 1: started
  HttpServer? httpServer;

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

  Future<shelf.Response> _httpHandler(shelf.Request request) async {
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
    var handler = const shelf.Pipeline()
        .addMiddleware(shelf.logRequests())
        .addHandler(_httpHandler);
    var httpServer = await shelf_io.serve(
      handler,
      InternetAddress.anyIPv4,
      9994,
    );

    setState(() {
      this.httpServer = httpServer;
      currentState = 1;
    });
  }

  void stopServer() {
    httpServer?.close();

    setState(() {
      httpServer = null;
      currentState = 0;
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
        SizedBox(height: 10),
        currentState == 1
            ? Column(
                spacing: 5,
                children: [
                  Row(
                    mainAxisAlignment: .center,
                    children: [
                      Icon(Icons.circle, color: Colors.green),
                      Text(
                        'Server currently running on port: ${httpServer!.port}',
                        style: TextStyle(fontSize: 16),
                      ),
                    ],
                  ),
                  ElevatedButton(
                    onPressed: stopServer,
                    child: Text('Stop Server', style: TextStyle(fontSize: 16)),
                  ),
                ],
              )
            : Column(
                spacing: 5,
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(Icons.circle, color: Colors.red),
                      Text(
                        'Server currently stopped',
                        style: TextStyle(fontSize: 16),
                      ),
                    ],
                  ),
                  ElevatedButton(
                    onPressed: startServer,
                    child: Text('Start Server', style: TextStyle(fontSize: 16)),
                  ),
                ],
              ),
      ],
    );
  }
}

class SendFilesWidget extends StatefulWidget {
  const SendFilesWidget({super.key});

  @override
  State<StatefulWidget> createState() => SendFilesState();
}

class SendFilesState extends State<SendFilesWidget> {
  List<PlatformFile> files = [];
  bool disableButtons = false;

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

  void addFiles() async {
    FilePickerResult? result = await FilePicker.pickFiles();

    if (result == null) {
      _showError(
        'No files selected',
        'Please select at least one file to send.',
      );
      return;
    }

    setState(() {
      for (final file in result.files) {
        files.add(file);
      }
    });

    toastification.show(
      type: ToastificationType.info,
      title: const Text('Files Added'),
      description: Text(
        '${result.files.length} files have been added and are ready to be sent.',
      ),
      autoCloseDuration: const Duration(seconds: 5),
      alignment: Alignment.bottomCenter,
      style: ToastificationStyle.flatColored,
      closeOnClick: true,
      pauseOnHover: true,
    );
  }

  void sendFiles() async {
    if (files.isEmpty) {
      _showError(
        'No files selected',
        'Please select at least one file to send.',
      );
      return;
    }

    setState(() {
      disableButtons = true;
    });

    final ip = Platform.isAndroid ? '192.168.178.36' : '192.168.178.25';
    final request = MultipartRequest('POST', Uri.parse('http://$ip:9994'));

    for (int i = 0; i < files.length; i++) {
      var file = files[i];
      request.files.add(await MultipartFile.fromPath("file[$i]", file.path!));
    }

    final toast = toastification.show(
      type: ToastificationType.info,
      title: const Text('Sending files'),
      description: Text('Sending ${files.length} files to the server...'),
      alignment: Alignment.bottomCenter,
      style: ToastificationStyle.flatColored,
    );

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

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        Text(
          'Send Files',
          style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold),
        ),
        SizedBox(height: 10),
        ListView.builder(
          shrinkWrap: true,
          itemCount: files.length,
          itemBuilder: (context, index) {
            final file = files[index];

            final mimeType = lookupMimeType(file.path!);

            if (mimeType != null && mimeType.startsWith("image/")) {
              return ListTile(
                leading: Image.file(
                  File(file.path!),
                  width: 50,
                  height: 50,
                  fit: BoxFit.cover,
                ),
                title: Text(file.name),
                // Display the biggest unit of the file size (KB, MB, GB) in the subtitle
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
        Row(
          mainAxisAlignment: .center,
          spacing: 20,
          children: [
            ElevatedButton.icon(
              onPressed: disableButtons ? null : addFiles,
              icon: Icon(Icons.upload_file),
              label: Text('Add files', style: TextStyle(fontSize: 16)),
            ),
            ElevatedButton.icon(
              onPressed: disableButtons ? null : sendFiles,
              icon: Icon(Icons.send),
              label: Text('Send files', style: TextStyle(fontSize: 16)),
            ),
          ],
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
