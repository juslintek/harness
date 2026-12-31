package dev.harness.mobile.features.chat

import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import dev.harness.mobile.core.model.ChannelView
import dev.harness.mobile.core.model.MessageView
import dev.harness.mobile.core.model.WsMessage
import dev.harness.mobile.core.store.SessionRepository
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch

class ChatViewModel(
    val repository: ChatRepository,
    val session: SessionRepository? = null,
    val wsFlow: Flow<WsMessage>? = null
) : ViewModel() {

    private val _state = MutableStateFlow(ChatUiState())
    val state: StateFlow<ChatUiState> = _state.asStateFlow()

    private var loadJob: Job? = null
    private var channelRefreshJob: Job? = null
    private var channelGeneration = 0
    private var olderCursor: String? = null
    private val deletedMessages = mutableSetOf<String>()

    init {
        val handle = session?.me?.value?.user?.name ?: session?.me?.value?.user?.email?.substringBefore('@')
        if (handle != null) _state.value = _state.value.copy(myHandle = handle)
        if (wsFlow != null) {
            viewModelScope.launch { wsFlow.collect { msg -> handleWsMessage(msg) } }
        }
    }

    fun load(orgSlug: String, initialChannelId: String? = null) {
        loadJob?.cancel()
        channelRefreshJob?.cancel()
        if (_state.value.orgSlug != orgSlug) resetChannel(null)
        _state.value = _state.value.copy(isLoading = true, orgSlug = orgSlug, errorMessage = null)
        loadJob = viewModelScope.launch {
            try {
                val channels = repository.getChannels(orgSlug)
                val orgMembers = repository.getOrgMembers(orgSlug)
                if (_state.value.orgSlug != orgSlug) return@launch
                val targetChannelId = initialChannelId?.takeIf { id -> channels.any { it.id == id } }
                    ?: _state.value.selectedChannelId?.takeIf { id -> channels.any { it.id == id } }
                    ?: channels.firstOrNull { it.kind == "org" }?.id
                    ?: channels.firstOrNull()?.id

                _state.value = _state.value.copy(
                    channels = channels,
                    orgMembers = orgMembers,
                    isLoading = false
                )
                resetChannel(targetChannelId)
                if (targetChannelId != null) loadChannelData(targetChannelId)
            } catch (e: Exception) {
                if (e is CancellationException) throw e
                if (_state.value.orgSlug != orgSlug) return@launch
                _state.value = _state.value.copy(
                    isLoading = false,
                    errorMessage = e.message ?: "Failed to load channels"
                )
            }
        }
    }

    fun selectChannel(channelId: String) {
        if (_state.value.selectedChannelId == channelId && _state.value.messages.isNotEmpty()) return
        resetChannel(channelId)
        loadChannelData(channelId)
    }

    private fun resetChannel(channelId: String?) {
        channelGeneration++
        olderCursor = null
        deletedMessages.clear()
        _state.value = _state.value.copy(
            selectedChannelId = channelId,
            messages = emptyList(),
            members = emptyList(),
            hasMoreOlder = channelId != null,
            isLoadingOlder = false,
            activeThreadRoot = null,
            threadMessages = emptyList(),
            isThreadLoading = false,
            mentionQuery = null,
            mentionSuggestions = emptyList(),
            errorMessage = null
        )
    }

    private fun loadChannelData(channelId: String) {
        val generation = channelGeneration
        markChannelRead(channelId)
        viewModelScope.launch {
            try {
                val members = repository.getChannelMembers(channelId)
                val rawMessages = repository.getMessages(channelId, limit = 50)
                if (generation != channelGeneration) return@launch
                olderCursor = pageCursor(rawMessages)
                _state.value = _state.value.copy(
                    members = members,
                    messages = mergeVisibleMessages(_state.value.messages, rawMessages),
                    hasMoreOlder = rawMessages.size >= 50,
                    errorMessage = null
                )
            } catch (e: Exception) {
                if (e is CancellationException) throw e
                if (generation == channelGeneration) {
                    _state.value = _state.value.copy(errorMessage = e.message ?: "Failed to load messages")
                }
            }
        }
    }

    fun loadOlderMessages() {
        val channelId = _state.value.selectedChannelId ?: return
        if (_state.value.isLoadingOlder || !_state.value.hasMoreOlder) return
        val cursor = olderCursor ?: return
        val generation = channelGeneration

        _state.value = _state.value.copy(isLoadingOlder = true)
        viewModelScope.launch {
            try {
                val older = repository.getMessages(channelId, limit = 50, before = cursor)
                if (generation != channelGeneration) return@launch
                olderCursor = pageCursor(older)
                _state.value = _state.value.copy(
                    messages = mergeVisibleMessages(older, _state.value.messages),
                    hasMoreOlder = older.size >= 50,
                    isLoadingOlder = false
                )
            } catch (e: Exception) {
                if (e is CancellationException) throw e
                if (generation == channelGeneration) {
                    _state.value = _state.value.copy(
                        isLoadingOlder = false,
                        errorMessage = e.message ?: "Failed to load older messages"
                    )
                }
            }
        }
    }

    fun sendMessage(body: String, threadRootId: String? = null) {
        val trimmed = body.trim()
        if (trimmed.isBlank()) return
        val channelId = _state.value.selectedChannelId ?: return
        val generation = channelGeneration

        viewModelScope.launch {
            try {
                val posted = repository.postMessage(channelId, trimmed, threadRootId)
                if (generation != channelGeneration || posted.id in deletedMessages) return@launch
                if (threadRootId == null) {
                    _state.value = _state.value.copy(messages = mergeMessages(_state.value.messages, listOf(posted)))
                } else {
                    val updatedMessages = _state.value.messages.map {
                        if (it.id == threadRootId) it.copy(replyCount = it.replyCount + 1) else it
                    }
                    _state.value = _state.value.copy(
                        threadMessages = if (_state.value.activeThreadRoot?.id == threadRootId) {
                            mergeMessages(_state.value.threadMessages, listOf(posted))
                        } else {
                            _state.value.threadMessages
                        },
                        messages = updatedMessages
                    )
                }
            } catch (e: Exception) {
                if (e is CancellationException) throw e
                if (generation == channelGeneration) {
                    _state.value = _state.value.copy(errorMessage = e.message ?: "Failed to send message")
                }
            }
        }
    }

    fun openThread(rootMessage: MessageView) {
        if (rootMessage.channelId != _state.value.selectedChannelId || rootMessage.id in deletedMessages) return
        val generation = channelGeneration
        _state.value = _state.value.copy(
            activeThreadRoot = rootMessage,
            isThreadLoading = true,
            threadMessages = emptyList()
        )
        viewModelScope.launch {
            try {
                val replies = repository.getMessages(rootMessage.channelId, limit = 100, threadRootId = rootMessage.id)
                if (generation != channelGeneration || _state.value.activeThreadRoot?.id != rootMessage.id) return@launch
                _state.value = _state.value.copy(
                    threadMessages = mergeVisibleMessages(replies, _state.value.threadMessages),
                    isThreadLoading = false
                )
            } catch (e: Exception) {
                if (e is CancellationException) throw e
                if (generation == channelGeneration && _state.value.activeThreadRoot?.id == rootMessage.id) {
                    _state.value = _state.value.copy(
                        isThreadLoading = false,
                        errorMessage = e.message ?: "Failed to load thread"
                    )
                }
            }
        }
    }

    fun closeThread() {
        _state.value = _state.value.copy(activeThreadRoot = null, threadMessages = emptyList(), isThreadLoading = false)
    }

    fun createDm(memberId: String, onCreated: ((ChannelView) -> Unit)? = null) {
        val slug = _state.value.orgSlug ?: return
        viewModelScope.launch {
            try {
                val dm = repository.createDm(slug, memberId)
                val exists = _state.value.channels.any { it.id == dm.id }
                val updated = if (exists) _state.value.channels else _state.value.channels + dm
                _state.value = _state.value.copy(channels = updated)
                selectChannel(dm.id)
                onCreated?.invoke(dm)
            } catch (e: Exception) {
                if (e is CancellationException) throw e
                _state.value = _state.value.copy(errorMessage = e.message ?: "Failed to create DM")
            }
        }
    }

    fun createGroup(name: String, memberIds: List<String>, onCreated: ((ChannelView) -> Unit)? = null) {
        val slug = _state.value.orgSlug ?: return
        viewModelScope.launch {
            try {
                val group = repository.createGroup(slug, name, memberIds)
                val exists = _state.value.channels.any { it.id == group.id }
                val updated = if (exists) _state.value.channels else _state.value.channels + group
                _state.value = _state.value.copy(channels = updated)
                selectChannel(group.id)
                onCreated?.invoke(group)
            } catch (e: Exception) {
                if (e is CancellationException) throw e
                _state.value = _state.value.copy(errorMessage = e.message ?: "Failed to create group")
            }
        }
    }

    fun markChannelRead(channelId: String) {
        val generation = channelGeneration
        val updated = _state.value.channels.map {
            if (it.id == channelId) it.copy(unread = 0) else it
        }
        _state.value = _state.value.copy(channels = updated)
        viewModelScope.launch {
            try {
                repository.markRead(channelId)
            } catch (e: Exception) {
                if (e is CancellationException) throw e
                if (generation == channelGeneration) {
                    _state.value = _state.value.copy(errorMessage = e.message ?: "Failed to mark channel read")
                }
            }
        }
    }

    fun handleWsMessage(msg: WsMessage) {
        when (msg) {
            is WsMessage.Chat -> {
                if (msg.channelId == _state.value.selectedChannelId) {
                    refreshMessages(msg)
                } else {
                    refreshChannels()
                }
            }
            WsMessage.ChatChannels -> refreshChannels()
            else -> Unit
        }
    }

    private fun refreshMessages(msg: WsMessage.Chat) {
        if (msg.deleted) {
            deletedMessages.add(msg.messageId)
            if (_state.value.activeThreadRoot?.id == msg.messageId) closeThread()
            _state.value = _state.value.copy(
                messages = _state.value.messages.filterNot { it.id == msg.messageId },
                threadMessages = _state.value.threadMessages.filterNot { it.id == msg.messageId }
            )
        }

        val generation = channelGeneration
        viewModelScope.launch {
            try {
                val raw = repository.getMessages(msg.channelId, limit = 50)
                if (generation != channelGeneration) return@launch
                val currentRoot = _state.value.activeThreadRoot
                _state.value = _state.value.copy(
                    messages = mergeVisibleMessages(_state.value.messages, raw),
                    activeThreadRoot = raw.firstOrNull { it.id == currentRoot?.id } ?: currentRoot
                )
                if (msg.threadRootId == null) refreshOlderEdit(msg, raw, generation)
                if (generation == channelGeneration) repository.markRead(msg.channelId)
            } catch (e: Exception) {
                if (e is CancellationException) throw e
                if (generation == channelGeneration) {
                    _state.value = _state.value.copy(errorMessage = e.message ?: "Failed to refresh messages")
                }
            }
        }

        val threadId = msg.threadRootId ?: return
        if (_state.value.activeThreadRoot?.id != threadId) return
        viewModelScope.launch {
            try {
                val replies = repository.getMessages(msg.channelId, limit = 100, threadRootId = threadId)
                if (generation != channelGeneration || _state.value.activeThreadRoot?.id != threadId) return@launch
                _state.value = _state.value.copy(threadMessages = mergeVisibleMessages(_state.value.threadMessages, replies))
                refreshOlderEdit(msg, replies, generation)
            } catch (e: Exception) {
                if (e is CancellationException) throw e
                if (generation == channelGeneration && _state.value.activeThreadRoot?.id == threadId) {
                    _state.value = _state.value.copy(errorMessage = e.message ?: "Failed to refresh thread")
                }
            }
        }
    }

    private suspend fun refreshOlderEdit(msg: WsMessage.Chat, latest: List<MessageView>, generation: Int) {
        if (msg.deleted || latest.any { it.id == msg.messageId }) return
        val threadId = msg.threadRootId
        val cached = if (threadId == null) _state.value.messages else _state.value.threadMessages
        val index = cached.indexOfFirst { it.id == msg.messageId }
        if (index < 0) return
        val next = cached.getOrNull(index + 1) ?: return
        val edited = repository.getMessages(
            msg.channelId, limit = 1, before = "${next.createdAt}:${next.id}", threadRootId = threadId
        ).singleOrNull() ?: return
        if (generation != channelGeneration || edited.id != msg.messageId || edited.id in deletedMessages) return

        val current = _state.value
        if (threadId != null && current.activeThreadRoot?.id != threadId) return
        val messages = if (threadId == null) current.messages else current.threadMessages
        val previous = messages.firstOrNull { it.id == edited.id } ?: return
        if ((previous.editedAt ?: 0) > (edited.editedAt ?: 0)) return
        val updated = messages.map { if (it.id == edited.id) edited else it }
        _state.value = if (threadId == null) {
            current.copy(
                messages = updated,
                activeThreadRoot = if (current.activeThreadRoot?.id == edited.id) edited else current.activeThreadRoot
            )
        } else {
            current.copy(threadMessages = updated)
        }
    }

    private fun refreshChannels() {
        val slug = _state.value.orgSlug ?: return
        channelRefreshJob?.cancel()
        channelRefreshJob = viewModelScope.launch {
            try {
                loadJob?.join()
                val channels = repository.getChannels(slug)
                if (_state.value.orgSlug != slug) return@launch
                _state.value = _state.value.copy(channels = channels)
                if (channels.none { it.id == _state.value.selectedChannelId }) {
                    val fallback = channels.firstOrNull { it.kind == "org" } ?: channels.firstOrNull()
                    resetChannel(fallback?.id)
                    if (fallback != null) loadChannelData(fallback.id)
                }
            } catch (e: Exception) {
                if (e is CancellationException) throw e
                if (_state.value.orgSlug == slug) {
                    _state.value = _state.value.copy(errorMessage = e.message ?: "Failed to refresh channels")
                }
            }
        }
    }

    private fun mergeVisibleMessages(existing: List<MessageView>, incoming: List<MessageView>): List<MessageView> =
        mergeMessages(existing, incoming).filterNot { it.id in deletedMessages }

    private fun pageCursor(messages: List<MessageView>): String? =
        messages.minWithOrNull(compareBy<MessageView> { it.createdAt }.thenBy { it.id })
            ?.let { "${it.createdAt}:${it.id}" }

    fun handleDeepLink(uri: String): Boolean {
        val (slug, channelId) = parseChatDeepLink(uri) ?: return false
        if (_state.value.orgSlug != slug) {
            load(slug, initialChannelId = channelId)
        } else {
            selectChannel(channelId)
        }
        return true
    }

    fun onInputTextChanged(text: String, caretPosition: Int) {
        val query = MentionUtils.extractMentionQuery(text, caretPosition)
        val availableMembers = _state.value.members.ifEmpty { _state.value.orgMembers }
        val suggestions = if (query != null) {
            MentionUtils.filterMembers(availableMembers, query)
        } else {
            emptyList()
        }
        _state.value = _state.value.copy(mentionQuery = query, mentionSuggestions = suggestions)
    }

    fun dismissMentionSuggestions() {
        _state.value = _state.value.copy(mentionQuery = null, mentionSuggestions = emptyList())
    }

    fun dismissError() {
        _state.value = _state.value.copy(errorMessage = null)
    }
}
