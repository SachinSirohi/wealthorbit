import 'dart:typed_data';

import 'package:image_picker/image_picker.dart';
import 'package:image_picker_android/image_picker_android.dart';
import 'package:image_picker_platform_interface/image_picker_platform_interface.dart';

/// An image ready to attach to a chat message.
class ChatImage {
  final Uint8List bytes;
  final String mimeType;
  const ChatImage(this.bytes, this.mimeType);
}

class ChatImageException implements Exception {
  final String message;
  const ChatImageException(this.message);
  @override
  String toString() => message;
}

/// Picks one photo for the chat and gets it small enough to send.
class ChatImagePicker {
  /// Longest side sent to the model. A phone photo is 12 megapixels or more;
  /// the model does not need them and every byte is uploaded on each request.
  static const maxSide = 1280.0;
  static const jpegQuality = 80;

  /// Largest image accepted after resizing. Base64 adds a third on top, and
  /// the gateway refuses request bodies over 30 MiB — this stays far below.
  static const maxBytes = 3 * 1024 * 1024;

  /// Opens the Android photo picker (no storage permission needed) and
  /// returns the chosen image, or null if the user backed out.
  static Future<ChatImage?> pick() async {
    final platform = ImagePickerPlatform.instance;
    if (platform is ImagePickerAndroid) platform.useAndroidPhotoPicker = true;

    final file = await ImagePicker().pickImage(
      source: ImageSource.gallery,
      maxWidth: maxSide,
      maxHeight: maxSide,
      imageQuality: jpegQuality,
      requestFullMetadata: false,
    );
    if (file == null) return null;
    return prepare(await file.readAsBytes());
  }

  /// Check that [bytes] are an image the service accepts and small enough.
  static ChatImage prepare(Uint8List bytes) {
    final mime = sniffMimeType(bytes);
    if (mime == null) {
      throw const ChatImageException(
          'That image format is not supported. Choose a JPEG or PNG photo.');
    }
    if (bytes.length > maxBytes) {
      throw const ChatImageException(
          'That image is too large to send. Choose a smaller one.');
    }
    return ChatImage(bytes, mime);
  }

  /// The image type, read from the file's first bytes rather than its name.
  static String? sniffMimeType(List<int> b) {
    if (b.length >= 3 && b[0] == 0xFF && b[1] == 0xD8 && b[2] == 0xFF) {
      return 'image/jpeg';
    }
    if (b.length >= 8 &&
        b[0] == 0x89 &&
        b[1] == 0x50 &&
        b[2] == 0x4E &&
        b[3] == 0x47) {
      return 'image/png';
    }
    if (b.length >= 12 &&
        b[0] == 0x52 &&
        b[1] == 0x49 &&
        b[2] == 0x46 &&
        b[3] == 0x46 &&
        b[8] == 0x57 &&
        b[9] == 0x45 &&
        b[10] == 0x42 &&
        b[11] == 0x50) {
      return 'image/webp';
    }
    return null;
  }
}
