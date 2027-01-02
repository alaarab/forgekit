package forgekit

import java.io.IOException
import java.time.Instant

sealed class ForgeError(message: String, val code: String? = null) : IOException(message) {
    class InvalidHost : ForgeError("Enter a valid forge address.")
    class Validation(message: String) : ForgeError(message)
    class Unsupported(message: String) : ForgeError(message)
    class InvalidResponse : ForgeError("The forge returned an invalid response.")
    class Unauthorized(message: String, code: String? = null) : ForgeError(message, code)
    /** An empty scope means the server did not identify the missing permission. */
    class MissingScope(val scope: String, code: String? = null) :
        ForgeError(if (scope.isEmpty()) "Your token is missing a required scope." else "Token requires $scope", code)
    class NotFound(code: String? = null) : ForgeError("The requested resource was not found.", code)
    class Conflict(message: String, code: String? = null) : ForgeError(message, code)
    class RateLimited(val until: Instant?, code: String? = null) : ForgeError("The forge is rate limiting requests.", code)
    class Server(val status: Int, message: String, code: String? = null) : ForgeError(message, code)
    class RedirectRejected : ForgeError("The forge sent an unexpected redirect.")
    class ResponseTooLarge : ForgeError("The forge response exceeded the size limit.")
}

sealed class GitboySignInError(message: String) : IOException(message) {
    class NotGitboyServer : GitboySignInError("That address doesn't answer like a gitboy server. Check the host name.")
    class ApprovalPageElsewhere : GitboySignInError("The approval page is on another address.")
}
