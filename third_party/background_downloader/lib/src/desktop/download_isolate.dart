import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../exceptions.dart';
import '../models.dart';
import '../task.dart';
import '../utils.dart';
import 'desktop_downloader.dart';
import 'isolate.dart';
import 'windows_part_resume.dart';

var taskRangeStartByte = 0; // Start of the Task's download range
String? eTagHeader;
late DownloadTask downloadTask; // global because filename may change

/// Windows only: the resumable partial this isolate writes into (see
/// [WindowsPartResume]), or null when the original temp-file flow is used.
String? windowsPartFile;

/// Windows only: whether the partial in [windowsPartFile] has validators on
/// disk, i.e. may be carried on by a later attempt.
bool windowsPartResumable = false;

/// Execute the download task
///
/// Sends updates via the [sendPort] and can be commanded to cancel/pause via
/// the [messagesToIsolate] queue
Future<void> doDownloadTask(
  DownloadTask task,
  ResumeData? resumeData,
  bool isResume,
  Duration requestTimeout,
  SendPort sendPort,
) async {
  // use downloadTask from here on as a 'global' variable in this isolate,
  // as we may change the filename of the task
  downloadTask = task;
  var filePath = await downloadTask.filePath();
  // Windows: the bytes go to `<file>.dlpart` beside the final file and stay
  // there across drops, pauses and restarts (see [WindowsPartResume]).
  final partPath = WindowsPartResume.enabled && downloadTask.hasFilename
      ? WindowsPartResume.partPath(filePath)
      : null;
  windowsPartFile = partPath;
  windowsPartResumable = false;
  if (partPath != null &&
      await _windowsAlreadyComplete(filePath, partPath, sendPort)) {
    return;
  }
  final saved = partPath == null
      ? null
      : await WindowsPartResume.readResumable(partPath);
  // tempFilePath is taken from [resumeDataString] if this is a resuming task.
  // Otherwise, it is a generated full path to the temp directory
  final tempFilePath = partPath ??
      (isResume && resumeData != null
          ? resumeData.tempFilepath
          : p.join(
              (await getTemporaryDirectory()).path,
              'com.bbflight.background_downloader${Random().nextInt(1 << 32).toString()}',
            ));
  final requiredStartByte = partPath != null
      ? saved?.bytes ?? 0
      : resumeData?.requiredStartByte ?? 0; // start for resume
  final eTag = resumeData?.eTag;
  if (partPath != null) {
    // What is on disk decides, not the engine's in-memory resume data.
    isResume = saved != null;
    windowsPartResumable = saved != null;
  } else {
    isResume = isResume &&
        await determineIfResumeIsPossible(tempFilePath, requiredStartByte);
  }
  final client = DesktopDownloader.httpClient;
  var request = http.Request(
    downloadTask.httpRequestMethod,
    Uri.parse(downloadTask.url),
  );
  request.headers.addAll(downloadTask.headers);
  request.persistentConnection = false;
  if (isResume) {
    final taskRangeHeader = downloadTask.headers['Range'] ?? '';
    final taskRange = parseRange(taskRangeHeader);
    taskRangeStartByte = taskRange.$1;
    final resumeRange = (taskRangeStartByte + requiredStartByte, taskRange.$2);
    final newRangeString = 'bytes=${resumeRange.$1}-${resumeRange.$2 ?? ""}';
    request.headers['Range'] = newRangeString;
    if (saved != null) {
      // A server that sees a changed file answers 200 with the whole file.
      final ifRange = WindowsPartResume.ifRangeFor(saved.checkpoint);
      if (ifRange != null) request.headers['If-Range'] = ifRange;
    }
  }
  if (downloadTask.post case String post) {
    request.body = post;
  }
  var resultStatus = TaskStatus.failed;
  try {
    final response = await client.send(request);
    if (!isCanceled) {
      eTagHeader = response.headers['etag'] ?? response.headers['ETag'];
      if (partPath != null) {
        final verdict = await _windowsPartVerdict(
          partPath: partPath,
          saved: saved,
          response: response,
          requestedStart: taskRangeStartByte + requiredStartByte,
        );
        if (verdict == _PartVerdict.startOver) {
          // The saved bytes belong to another version of the file (or the
          // server cannot continue them): drop them and fetch from 0.
          return await doDownloadTask(
            task,
            null,
            false,
            requestTimeout,
            sendPort,
          );
        }
        if (verdict == _PartVerdict.wholeFile) isResume = false;
      }
      final acceptRangesHeader = response.headers['accept-ranges'];
      final serverAcceptsRanges =
          acceptRangesHeader == 'bytes' || response.statusCode == 206;
      var taskCanResume = false;
      if (downloadTask.allowPause) {
        // determine if this task can be paused
        taskCanResume = serverAcceptsRanges;
        sendPort.send(('taskCanResume', taskCanResume));
      }
      isResume =
          isResume && response.statusCode == 206; // confirm resume response
      // The Windows partial was validated above (ETag, Last-Modified, size).
      if (partPath == null &&
          isResume &&
          (eTagHeader != eTag || eTag?.startsWith('W/') == true)) {
        throw TaskException('Cannot resume: ETag is not identical, or is weak');
      }
      if (!downloadTask.hasFilename) {
        downloadTask = await taskWithSuggestedFilename(
          downloadTask,
          response.headers,
          true,
        );
        // update the filePath by replacing the last segment with the new filename
        filePath = p.join(p.dirname(filePath), downloadTask.filename);
        log.finest(
          'Suggested filename for taskId ${task.taskId}: ${task.filename}',
        );
      }
      responseHeaders = response.headers;
      responseStatusCode = response.statusCode;
      extractContentType(response.headers);
      if (okResponses.contains(response.statusCode)) {
        resultStatus = await processOkDownloadResponse(
          filePath,
          tempFilePath,
          serverAcceptsRanges,
          taskCanResume,
          isResume,
          requestTimeout,
          response,
          sendPort,
        );
      } else {
        // not an OK response
        responseBody = await responseContent(response);
        if (response.statusCode == 404) {
          resultStatus = TaskStatus.notFound;
        } else {
          taskException = TaskHttpException(
            responseBody?.isNotEmpty == true
                ? responseBody!
                : response.reasonPhrase ?? 'Invalid HTTP Request',
            response.statusCode,
          );
        }
      }
    }
  } catch (e) {
    logError(downloadTask, e.toString());
    setTaskError(e);
  }
  if (isCanceled) {
    // cancellation overrides other results
    resultStatus = TaskStatus.canceled;
  }
  processStatusUpdateInIsolate(downloadTask, resultStatus, sendPort);
}

/// Windows only: finishes the task without downloading anything when an
/// earlier attempt already saved all of its bytes: a finished chunk of a
/// multi-connection download (kept with its validators), or a partial that
/// holds the whole range. Asking for `bytes=<total>-` there would get a 416
/// and throw the whole file away.
///
/// The saved bytes are only trusted after [_probeSavedBytes] confirms the
/// server still has the same file. Returns true when the task was finished
/// here (its final status is already sent through [sendPort]).
Future<bool> _windowsAlreadyComplete(
  String filePath,
  String partPath,
  SendPort sendPort,
) async {
  ({PartCheckpoint checkpoint, int bytes})? complete;
  var finishedChunk = false;
  if (WindowsPartResume.isChunkFile(filePath) &&
      downloadTask.headers.containsKey('Range')) {
    final range = parseRange(downloadTask.headers['Range']!);
    final end = range.$2;
    if (end != null) {
      complete = await WindowsPartResume.readFinishedChunk(
        filePath,
        end - range.$1 + 1,
      );
      finishedChunk = complete != null;
    }
  }
  if (complete == null) {
    final saved = await WindowsPartResume.readResumable(partPath);
    final expected = saved?.checkpoint.expectedLength;
    if (saved != null && expected != null && saved.bytes == expected) {
      complete = saved;
    }
  }
  if (complete == null) return false;
  final verdict = await _probeSavedBytes(complete.checkpoint, complete.bytes);
  switch (verdict) {
    case _SavedBytes.same:
      if (!finishedChunk) {
        await WindowsPartResume.promote(
          partPath,
          filePath,
          keepCheckpoint: WindowsPartResume.isChunkFile(filePath),
        );
      }
      processStatusUpdateInIsolate(
        downloadTask,
        isCanceled ? TaskStatus.canceled : TaskStatus.complete,
        sendPort,
      );
      return true;
    case _SavedBytes.changed:
      // Another version of the file: these bytes can never be used.
      if (finishedChunk) {
        await WindowsPartResume.discardFinished(filePath);
      } else {
        await WindowsPartResume.discard(partPath);
      }
      return false;
    case _SavedBytes.unknown:
      return false;
  }
}

/// What [_probeSavedBytes] found out about bytes saved by an earlier attempt.
enum _SavedBytes {
  /// The server still serves the same file: the bytes are good.
  same,

  /// The file changed, or the server ignores Range: start again.
  changed,

  /// No answer to go by (network error, HTTP error): decide as usual.
  unknown,
}

/// Windows only: asks the server for the last of the [bytes] saved bytes
/// described by [checkpoint] (`Range` plus `If-Range`) and checks the answer
/// with [WindowsPartResume.resumeMatches]. A one-byte request is the cheapest
/// way to confirm a finished download is still the file on the server.
Future<_SavedBytes> _probeSavedBytes(
  PartCheckpoint checkpoint,
  int bytes,
) async {
  final lastByte = checkpoint.rangeStart + bytes - 1;
  final request = http.Request(
    downloadTask.httpRequestMethod,
    Uri.parse(downloadTask.url),
  );
  request.headers.addAll(downloadTask.headers);
  request.headers['Range'] = 'bytes=$lastByte-$lastByte';
  final ifRange = WindowsPartResume.ifRangeFor(checkpoint);
  if (ifRange != null) request.headers['If-Range'] = ifRange;
  request.persistentConnection = false;
  if (downloadTask.post case String post) {
    request.body = post;
  }
  try {
    final response = await DesktopDownloader.httpClient.send(request);
    // Never read a whole-file answer: only its status matters.
    try {
      await response.stream.listen(null).cancel();
    } catch (_) {}
    if (WindowsPartResume.resumeMatches(
      checkpoint: checkpoint,
      statusCode: response.statusCode,
      headers: response.headers,
      requestedStart: lastByte,
    )) {
      responseHeaders = response.headers;
      responseStatusCode = response.statusCode;
      extractContentType(response.headers);
      return _SavedBytes.same;
    }
    final status = response.statusCode;
    return status == 200 || status == 206 || status == 416
        ? _SavedBytes.changed
        : _SavedBytes.unknown;
  } catch (e) {
    return _SavedBytes.unknown;
  }
}

/// What [_windowsPartVerdict] decided about a Windows partial.
enum _PartVerdict {
  /// Append the response to the saved bytes.
  carryOn,

  /// The response is the whole file: write it from byte 0.
  wholeFile,

  /// Drop the saved bytes and send a fresh request.
  startOver,

  /// Not a response to write (an HTTP error): leave the partial as it is.
  keep,
}

/// Windows only: checks [response] against the partial at [partPath] and
/// writes the validator file for the bytes about to be written.
///
/// [saved] is what was on disk when the request was made (null for a fresh
/// download) and [requestedStart] the absolute byte the request asked for.
Future<_PartVerdict> _windowsPartVerdict({
  required String partPath,
  required ({PartCheckpoint checkpoint, int bytes})? saved,
  required http.StreamedResponse response,
  required int requestedStart,
}) async {
  final status = response.statusCode;
  final taskRange = parseRange(downloadTask.headers['Range'] ?? '');
  final asksForRange = downloadTask.headers.containsKey('Range');
  Future<void> drop() async {
    try {
      await response.stream.listen(null).cancel();
    } catch (_) {}
  }

  if (saved != null) {
    if (WindowsPartResume.resumeMatches(
      checkpoint: saved.checkpoint,
      statusCode: status,
      headers: response.headers,
      requestedStart: requestedStart,
    )) {
      windowsPartResumable = true;
      return _PartVerdict.carryOn;
    }
    // A whole-file answer to a whole-file task: the server ignored the
    // Range (or If-Range saw a change). Keep this response, from byte 0.
    if (status == 200 && !asksForRange) {
      await WindowsPartResume.discard(partPath);
    } else if (status == 200 || status == 206 || status == 416) {
      await drop();
      await WindowsPartResume.discard(partPath);
      return _PartVerdict.startOver;
    } else {
      return _PartVerdict.keep;
    }
  }
  if (status != 200 && status != 206) return _PartVerdict.keep;
  await WindowsPartResume.discard(partPath);
  final checkpoint = WindowsPartResume.checkpointFor(
    statusCode: status,
    headers: response.headers,
    rangeStart: taskRange.$1,
    rangeEnd: taskRange.$2,
  );
  if (checkpoint != null) {
    try {
      await checkpoint.write(WindowsPartResume.checkpointPath(partPath));
      windowsPartResumable = true;
    } catch (_) {
      windowsPartResumable = false;
    }
  }
  return saved == null ? _PartVerdict.carryOn : _PartVerdict.wholeFile;
}

/// Return true if resume is possible
///
/// Confirms that file at [tempFilePath] exists and its length equals
/// [requiredStartByte]
Future<bool> determineIfResumeIsPossible(
  String tempFilePath,
  int requiredStartByte,
) async {
  if (File(tempFilePath).existsSync()) {
    if (await File(tempFilePath).length() == requiredStartByte) {
      return true;
    } else {
      log.fine('Partially downloaded file is corrupted, resume not possible');
    }
  } else {
    log.fine('Partially downloaded file not available, resume not possible');
  }
  return false;
}

/// Process response with valid response code
///
/// Performs the actual bytes transfer from response to a temp file,
/// and handles the result of the transfer:
/// - .complete -> copy temp to final file location
/// - .failed -> delete temp file
/// - .paused -> post resume information
Future<TaskStatus> processOkDownloadResponse(
  String filePath,
  String tempFilePath,
  bool serverAcceptsRanges,
  bool taskCanResume,
  bool isResume,
  Duration requestTimeout,
  http.StreamedResponse response,
  SendPort sendPort,
) async {
  // contentLength is extracted from response header, and if not available
  // we attempt to extract from [Task.headers], allowing developer to
  // set the content length if already known
  final contentLength = getContentLength(response.headers, downloadTask);
  isResume = isResume && response.statusCode == 206;
  if (isResume && !await prepareResume(response, tempFilePath)) {
    if (windowsPartFile != null) {
      await WindowsPartResume.discard(tempFilePath);
    } else {
      deleteTempFile(tempFilePath);
    }
    return TaskStatus.failed;
  }
  var resultStatus = TaskStatus.failed;
  var actualTempFilePath = tempFilePath;
  IOSink? outStream;
  try {
    // do the actual download
    try {
      Directory(p.dirname(actualTempFilePath)).createSync(recursive: true);
      outStream = File(
        actualTempFilePath,
      ).openWrite(mode: isResume ? FileMode.append : FileMode.write);
    } catch (e) {
      // The Windows partial already lives in the target folder.
      if (!isResume && windowsPartFile == null) {
        // Fallback to the target download directory as a hidden file
        final targetDir = p.dirname(filePath);
        Directory(targetDir).createSync(recursive: true);
        actualTempFilePath = p.join(
          targetDir,
          '.${p.basename(tempFilePath)}',
        );
        log.info(
          'Standard temporary directory not writeable ($e). '
          'Falling back to target directory temp file: $actualTempFilePath',
        );
        outStream = File(
          actualTempFilePath,
        ).openWrite(mode: FileMode.write);
      } else {
        rethrow;
      }
    }
    final transferBytesResult = await transferBytes(
      response.stream,
      outStream,
      contentLength,
      downloadTask,
      sendPort,
      requestTimeout,
    );
    switch (transferBytesResult) {
      case TaskStatus.complete:
        // copy file to destination, creating dirs if needed
        await outStream.flush();
        if (windowsPartFile != null) {
          // Same folder: a rename, not a second copy of the whole file.
          await outStream.close();
          // A chunk keeps its validators: a later attempt (after a sibling
          // failed, a restart or a Retry) reuses it instead of fetching it.
          await WindowsPartResume.promote(
            actualTempFilePath,
            filePath,
            keepCheckpoint: WindowsPartResume.isChunkFile(filePath),
          );
        } else {
          final dirPath = p.dirname(filePath);
          Directory(dirPath).createSync(recursive: true);
          File(actualTempFilePath).copySync(filePath);
        }
        resultStatus = TaskStatus.complete;

      case TaskStatus.canceled:
        // Windows keeps the partial: a chunk is canceled when a sibling
        // fails, and the app removes leftovers itself on a user cancel.
        if (windowsPartFile == null) deleteTempFile(actualTempFilePath);
        resultStatus = TaskStatus.canceled;

      case TaskStatus.paused when windowsPartFile != null:
        // The partial and its validators are already on disk.
        if (taskCanResume) {
          sendPort.send((
            'resumeData',
            actualTempFilePath,
            bytesTotal + startByte,
            eTagHeader,
          ));
        }
        resultStatus = TaskStatus.paused;

      case TaskStatus.paused:
        if (taskCanResume) {
          sendPort.send((
            'resumeData',
            actualTempFilePath,
            bytesTotal + startByte,
            eTagHeader,
          ));
          resultStatus = TaskStatus.paused;
        } else {
          taskException = TaskResumeException(
            'Task was paused but cannot resume',
          );
          resultStatus = TaskStatus.failed;
        }

      case TaskStatus.failed:
        break;

      default:
        throw ArgumentError('Cannot process $transferBytesResult');
    }
  } catch (e) {
    logError(downloadTask, e.toString());
    setTaskError(e);
  } finally {
    try {
      try {
        await outStream?.close();
      } catch (_) {}
      if (windowsPartFile != null) {
        if (resultStatus == TaskStatus.failed) {
          if (windowsPartResumable) {
            if (serverAcceptsRanges && bytesTotal + startByte > 0) {
              sendPort.send((
                'resumeData',
                actualTempFilePath,
                bytesTotal + startByte,
                eTagHeader,
              ));
            }
          } else {
            // No validators (no range support): nothing to carry on from.
            await WindowsPartResume.discard(actualTempFilePath);
          }
        }
      } else if (resultStatus == TaskStatus.failed &&
          serverAcceptsRanges &&
          bytesTotal + startByte > 1 << 20) {
        // send ResumeData to allow resume after fail
        sendPort.send((
          'resumeData',
          actualTempFilePath,
          bytesTotal + startByte,
          eTagHeader,
        ));
      } else if (resultStatus != TaskStatus.paused) {
        File(actualTempFilePath).deleteSync();
      }
    } catch (e) {
      logError(
          downloadTask, 'Could not delete temp file $actualTempFilePath: $e');
    }
  }
  return resultStatus;
}

/// Prepare for resume if possible
///
/// Returns true if task can continue, false if task failed.
/// Extracts and parses Range headers, and truncates temp file
Future<bool> prepareResume(
  http.StreamedResponse response,
  String tempFilePath,
) async {
  final range = response.headers['content-range'];
  if (range == null) {
    log.fine('Could not process partial response Content-Range');
    taskException = TaskResumeException(
      'Could not process partial response Content-Range',
    );
    return false;
  }
  final contentRangeRegEx = RegExp(r"(\d+)-(\d+)/(\d+)");
  final matchResult = contentRangeRegEx.firstMatch(range);
  if (matchResult == null) {
    log.fine('Could not process partial response Content-Range $range');
    taskException = TaskResumeException(
      'Could not process '
      'partial response Content-Range $range',
    );
    return false;
  }
  final start = int.parse(matchResult.group(1) ?? '0');
  final end = int.parse(matchResult.group(2) ?? '0');
  final total = int.parse(matchResult.group(3) ?? '0');
  final tempFile = File(tempFilePath);
  final tempFileLength = await tempFile.length();
  log.finest(
    'Resume start=$start, end=$end of total=$total bytes, tempFile = $tempFileLength bytes',
  );
  startByte = start - taskRangeStartByte; // relative to start of range
  if (startByte > tempFileLength) {
    log.fine('Offered range not feasible: $range with startByte $startByte');
    taskException = TaskResumeException(
      'Offered range not feasible: $range with startByte $startByte',
    );
    return false;
  }
  try {
    final file = await tempFile.open(mode: FileMode.writeOnlyAppend);
    await file.truncate(startByte);
    file.close();
  } on FileSystemException {
    log.fine('Could not truncate temp file');
    taskException = TaskResumeException('Could not truncate temp file');
    return false;
  }
  return true;
}

/// Delete the temporary file
void deleteTempFile(String tempFilePath) async {
  try {
    File(tempFilePath).deleteSync();
  } on FileSystemException {
    log.fine('Could not delete temp file $tempFilePath');
  }
}

/// Extract content type from [headers] and set [mimeType] and [charSet]
void extractContentType(Map<String, String> headers) {
  final contentType = headers['content-type'];
  if (contentType != null) {
    final regEx = RegExp(r'(.*);\s*charset\s*=(.*)');
    final match = regEx.firstMatch(contentType);
    if (match != null) {
      mimeType = match.group(1);
      charSet = match.group(2);
    } else {
      mimeType = contentType;
    }
  }
}
