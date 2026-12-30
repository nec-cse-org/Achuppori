import 'package:file_picker_web/file_picker_web.dart';

/// By default the plugin reports a cancelled pick 500 ms after the page regains focus.
/// Phones can take longer to hand over the file, and it was then dropped silently.
/// The browser's own cancel event still ends a dismissed pick.
const filePickerWebOptions = FilePickerWebOptions(
  cancelUploadOnWindowBlur: false,
);
