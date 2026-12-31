package dev.harness.mobile.features.chat

import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.test.ext.junit.runners.AndroidJUnit4
import dev.harness.mobile.core.crypto.InMemoryTokenStore
import dev.harness.mobile.core.model.ChannelView
import dev.harness.mobile.core.model.ChatMember
import dev.harness.mobile.core.model.MessageView
import dev.harness.mobile.core.model.WsMessage
import dev.harness.mobile.core.network.HarnessWsClient
import dev.harness.mobile.core.store.SessionRepository
import dev.harness.mobile.theme.StudioNorthTheme
import kotlinx.coroutines.flow.MutableSharedFlow
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class ChatRealtimeTest {
    @get:Rule
    val composeRule = createComposeRule()

    @Test
    fun deletedReplyAndRemovedChannelDisappearFromChat() {
        val general = ChannelView("general", "acme", "org", "General")
        val project = ChannelView("project", "acme", "project", "Project")
        val root = MessageView("root", project.id, body = "Project discussion", createdAt = 1, replyCount = 1)
        val reply = MessageView("reply", project.id, body = "Replica reply", createdAt = 2, threadRootId = root.id)
        val fallback = MessageView("general-root", general.id, body = "General discussion", createdAt = 1)
        val channels = mutableListOf(general, project)
        val messages = mutableListOf(root, reply, fallback)
        val repo = object : ChatRepository {
            override suspend fun getChannels(orgSlug: String) = channels.toList()
            override suspend fun getChannelMembers(channelId: String) = emptyList<ChatMember>()
            override suspend fun getOrgMembers(orgSlug: String) = emptyList<ChatMember>()
            override suspend fun getMessages(channelId: String, limit: Int, before: String?, threadRootId: String?) =
                messages.filter { it.channelId == channelId && it.threadRootId == threadRootId }
            override suspend fun markRead(channelId: String) = true
            override suspend fun createDm(orgSlug: String, memberId: String) = error("Unexpected DM creation")
            override suspend fun createGroup(orgSlug: String, name: String, memberIds: List<String>) = error("Unexpected group creation")
            override suspend fun postMessage(channelId: String, body: String, threadRootId: String?) = error("Unexpected post")
        }
        val events = MutableSharedFlow<WsMessage>(extraBufferCapacity = 1)
        val decoder = HarnessWsClient(
            wsUrl = "ws://localhost/ws",
            tokenProvider = { null },
            originProvider = { "http://localhost" }
        )
        val session = SessionRepository(InMemoryTokenStore())
        val viewModel = ChatViewModel(repo, session, events)
        composeRule.setContent {
            StudioNorthTheme {
                ChatScreen(session = session, viewModel = viewModel)
            }
        }
        composeRule.runOnIdle { viewModel.load("acme", initialChannelId = project.id) }
        composeRule.onNodeWithText("💬 1 reply").performClick()
        composeRule.onNodeWithText(reply.body).assertIsDisplayed()

        composeRule.runOnIdle {
            messages.remove(reply)
            messages[0] = root.copy(replyCount = 0)
            val event = """{"type":"chat","channelId":"project","messageId":"reply","threadRootId":"root","deleted":true}"""
            check(events.tryEmit(requireNotNull(decoder.decodeMessage(event))))
        }
        composeRule.onNodeWithText("No replies yet. Start the thread!").assertIsDisplayed()
        composeRule.onNodeWithText(reply.body).assertDoesNotExist()

        composeRule.runOnIdle {
            channels.remove(project)
            check(events.tryEmit(requireNotNull(decoder.decodeMessage("""{"type":"chatChannels"}"""))))
        }
        composeRule.onNodeWithText("Thread").assertDoesNotExist()
        composeRule.onNodeWithText(root.body).assertDoesNotExist()
        composeRule.onNodeWithText(fallback.body).assertIsDisplayed()
    }
}
