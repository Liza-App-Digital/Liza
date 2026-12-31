import 'package:liza/utils/web_upload_transport.dart';

/// На нативных платформах Web XHR транспорт не используется.
WebMediaUploadFn? get platformWebMediaUpload => null;
