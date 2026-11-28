package forgekit

import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.decodeFromJsonElement
import kotlinx.serialization.json.encodeToJsonElement
import kotlinx.serialization.json.jsonObject
import kotlin.test.Test

class ContractFixtureTest {
    private val json = ContractFixture.json

    @Test
    fun gitboyRunnerHarnessesProduceTheSharedComputerModel() {
        val fixture = ContractFixture.load("gitboy/runners")
        val runners = json.decodeFromJsonElement<List<RunnerRow>>(fixture.response.body)
        val computers = runners.filter { it.capabilities.agentV1 != false && it.harnesses.isNotEmpty() }
            .map { Computer(Runner(it.id), it.harnesses) }
        val expectedComputers = fixture.expected.jsonObject.getValue("computers")
        fixture.copy(expected = expectedComputers).assertModel(json.encodeToJsonElement(computers))
    }

    @Test
    fun githubUserProducesTheSharedUserModel() {
        val fixture = ContractFixture.load("github/user")
        val row = json.decodeFromJsonElement<UserRow>(fixture.response.body)
        fixture.assertModel(json.encodeToJsonElement(User(row.login, row.name, row.avatarURL)))
    }

    @Serializable
    private data class RunnerRow(
        val id: String,
        val capabilities: Capabilities,
        @SerialName("agent_harnesses") val harnesses: List<String>,
    )

    @Serializable
    private data class Capabilities(@SerialName("agent_v1") val agentV1: Boolean? = null)

    @Serializable
    private data class Runner(val runnerID: String)

    @Serializable
    private data class Computer(val runner: Runner, val harnesses: List<String>)

    @Serializable
    private data class UserRow(
        val login: String,
        val name: String?,
        @SerialName("avatar_url") val avatarURL: String?,
    )

    @Serializable
    private data class User(val login: String, val displayName: String?, val avatarURL: String?)
}
