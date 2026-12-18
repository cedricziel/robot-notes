import 'package:flutter/foundation.dart';
import 'package:shared/shared.dart';

/// Base type for everything [RobotNotesClient] throws so callers can write
/// a single `on ApiException` and still drill down for specific cases.
@immutable
sealed class ApiException implements Exception {
  const ApiException({required this.statusCode, this.message});

  final int statusCode;
  final String? message;

  @override
  String toString() =>
      '$runtimeType(status: $statusCode'
      '${message == null ? '' : ', message: $message'})';
}

/// 401 — bearer key was missing or rejected. Bubble this to the UI as
/// "your key is no longer valid; please re-run setup".
class UnauthorizedException extends ApiException {
  const UnauthorizedException({super.message}) : super(statusCode: 401);
}

/// 404 — note (or other addressable resource) does not exist on this server.
class NotFoundException extends ApiException {
  const NotFoundException({super.message}) : super(statusCode: 404);
}

/// 400 — malformed request. The server's `message` field is the only
/// caller-actionable signal; we plumb it through verbatim.
class BadRequestException extends ApiException {
  const BadRequestException({super.message}) : super(statusCode: 400);
}

/// 409 — `If-Match: <version>` was stale, or (for endpoints such as
/// `PUT /databases/{id}` that don't version a [Note]) some other optimistic
/// concurrency check failed. When the conflict is on a note, the server
/// returns its current state in the body so the UI can show a 3-way diff or
/// "discard mine / take theirs" prompt without a second round-trip; other
/// `version_conflict` bodies omit `current` entirely, in which case this
/// carries `null` and the caller falls back to the [ApiException.message].
class VersionConflictException extends ApiException {
  const VersionConflictException({required this.current, super.message})
    : super(statusCode: 409);

  final Note? current;
}

/// 423 — somebody else holds the editor lock. Includes their identity and
/// when the lock expires, so the UI can show "Alice is editing (3:42 left)".
class LockedException extends ApiException {
  const LockedException({required this.lock, super.message})
    : super(statusCode: 423);

  final Lock lock;
}

/// 409 — a move (`path` change on `PUT /notes/{id}` or `POST /notes`) would
/// collide with a note that already occupies the target path (exact or
/// case-only match). The server does not echo the colliding path back, so
/// callers name it from the path they themselves just tried to move to.
class PathConflictException extends ApiException {
  const PathConflictException({super.message}) : super(statusCode: 409);
}

/// 413 — an upload exceeded the server's configured max size.
class PayloadTooLargeException extends ApiException {
  const PayloadTooLargeException({super.message}) : super(statusCode: 413);
}

/// Anything else non-2xx that we don't model specifically. Keeps a single
/// well-known type so callers don't have to handle raw `http.Response`s.
class ApiServerException extends ApiException {
  const ApiServerException({required super.statusCode, super.message});
}

class ForbiddenException extends ApiException {
  const ForbiddenException({super.message}) : super(statusCode: 403);
}

class KnowledgeConflictException extends ApiException {
  const KnowledgeConflictException({required this.details, super.message})
    : super(statusCode: 409);
  final Map<String, dynamic> details;
}

/// The request never got an HTTP response (offline, DNS, connection reset).
/// [statusCode] is 0. Callers keep local state so the user can retry.
class NetworkException extends ApiException {
  const NetworkException({super.message = 'Could not reach the server'})
    : super(statusCode: 0);
}
