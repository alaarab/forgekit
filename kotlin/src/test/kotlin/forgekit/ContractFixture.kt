package forgekit

import java.io.File
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlin.test.assertEquals

@Serializable
internal data class ContractFixture(
    val request: Request,
    val response: Response,
    val legacy: Response? = null,
    val expected: JsonElement,
    val required: List<String>,
) {
    @Serializable
    data class Request(val method: String, val path: String)

    @Serializable
    data class Response(val status: Int, val body: JsonElement)

    fun assertModel(actual: JsonElement) {
        assertEquals(expected, actual.projectedOnto(expected), "${request.method} ${request.path}")
    }

    companion object {
        val json = Json { ignoreUnknownKeys = true }

        fun load(name: String): ContractFixture {
            val root = File(checkNotNull(System.getProperty("forgekit.fixtures")))
            return json.decodeFromString(File(root, "$name.json").readText())
        }
    }
}

private fun JsonElement.projectedOnto(expected: JsonElement): JsonElement = when {
    this is JsonObject && expected is JsonObject -> JsonObject(
        filterKeys { it in expected }.mapValues { (key, value) -> value.projectedOnto(expected.getValue(key)) }
    )
    this is JsonArray && expected is JsonArray && size == expected.size ->
        JsonArray(zip(expected).map { (actual, shape) -> actual.projectedOnto(shape) })
    else -> this
}
