package dev.harness.mobile.features.onboarding

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import dev.harness.mobile.core.crypto.DeviceKeySigner
import dev.harness.mobile.core.model.MobilePairVerifyBody
import dev.harness.mobile.core.network.HarnessApiClient
import dev.harness.mobile.core.store.InstanceRepository
import dev.harness.mobile.core.store.SessionRepository
import dev.harness.mobile.server.HarnessServerService
import dev.harness.mobile.server.LocalServerState
import dev.harness.mobile.theme.ActionPill
import dev.harness.mobile.theme.RaisedCard
import dev.harness.mobile.theme.SecondaryLinkButton
import dev.harness.mobile.theme.StudioNorthTheme
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

enum class AndroidOnboardingMode {
    HOST_HERE,
    CONNECT_EXISTING,
    INSTALL_OTHER
}

data class PlatformGuide(
    val key: String,
    val label: String,
    val installCmd: String,
    val serviceCmd: String,
    val note: String
)

val ANDROID_PLATFORM_GUIDES = listOf(
    PlatformGuide(
        "macos",
        "macOS Service (launchd)",
        "curl -fsSL https://github.com/juslintek/harness/releases/latest/download/install.sh | sh",
        "harness service install --port 4100",
        "Runs full control plane + sandbox-exec agent workers as a LaunchAgent."
    ),
    PlatformGuide(
        "linux",
        "Linux Service (systemd)",
        "curl -fsSL https://github.com/juslintek/harness/releases/latest/download/install.sh | sh",
        "harness service install --port 4100",
        "Runs full control plane + bubblewrap agent workers as a systemd user service."
    ),
    PlatformGuide(
        "windows",
        "Windows (WSL2)",
        "curl -fsSL https://github.com/juslintek/harness/releases/latest/download/install.sh | sh",
        "~/.local/bin/harness service install --port 4100",
        "Run both commands inside a WSL2 Linux distribution with systemd enabled."
    ),
    PlatformGuide(
        "ios",
        "iOS App (Remote / Foreground Hub)",
        "On a Mac, run xcodegen generate in the ios directory. Open Harness.xcodeproj in Xcode, select your signing team and run on your device. The release IPA is unsigned.",
        "Open Harness -> Onboarding Wizard",
        "iOS suspends background servers and forbids local claude/codex CLIs."
    )
)

@Composable
fun OnboardingWizardScreen(
    instanceRepo: InstanceRepository,
    sessionRepo: SessionRepository,
    deviceKeySigner: DeviceKeySigner,
    onConnectExisting: () -> Unit,
    modifier: Modifier = Modifier
) {
    val colors = StudioNorthTheme.colors
    val context = LocalContext.current
    val clipboard = LocalClipboardManager.current
    val scope = rememberCoroutineScope()
    val serverState by HarnessServerService.state.collectAsState()

    var mode by remember { mutableStateOf(AndroidOnboardingMode.HOST_HERE) }
    var portInput by remember { mutableStateOf("4100") }
    var selectedGuideKey by remember { mutableStateOf("macos") }
    var statusNotice by remember { mutableStateOf<String?>(null) }
    var errorMessage by remember { mutableStateOf<String?>(null) }
    var busy by remember { mutableStateOf(false) }

    Column(
        modifier = modifier
            .fillMaxSize()
            .background(colors.surface)
            .verticalScroll(rememberScrollState())
            .padding(20.dp),
        verticalArrangement = Arrangement.spacedBy(14.dp)
    ) {
        Text(
            text = "Harness Setup Wizard",
            fontSize = 24.sp,
            fontWeight = FontWeight.Bold,
            color = colors.ink
        )
        Text(
            text = "Host the Harness control plane on this Android device, connect to an existing server, or install a server on Mac, Linux, or Windows.",
            fontSize = 13.sp,
            color = colors.inkMuted
        )

        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            SecondaryLinkButton(
                text = "Host Here",
                onClick = { mode = AndroidOnboardingMode.HOST_HERE },
                modifier = Modifier.testTag("wizard.mode.host")
            )
            SecondaryLinkButton(
                text = "Connect",
                onClick = { onConnectExisting() },
                modifier = Modifier.testTag("wizard.mode.connect")
            )
            SecondaryLinkButton(
                text = "Other OS",
                onClick = { mode = AndroidOnboardingMode.INSTALL_OTHER },
                modifier = Modifier.testTag("wizard.mode.other")
            )
        }

        statusNotice?.let {
            Text(text = it, color = colors.accent, fontSize = 13.sp)
        }
        errorMessage?.let {
            Text(text = it, color = colors.danger, fontSize = 13.sp)
        }

        when (mode) {
            AndroidOnboardingMode.HOST_HERE -> {
                RaisedCard(modifier = Modifier.fillMaxWidth()) {
                    Column(
                        modifier = Modifier.padding(16.dp),
                        verticalArrangement = Arrangement.spacedBy(12.dp)
                    ) {
                        Text(
                            text = "Host Control Plane on Android",
                            fontSize = 17.sp,
                            fontWeight = FontWeight.SemiBold,
                            color = colors.ink
                        )
                        Text(
                            text = "Runs the Harness HTTP control-plane hub (board, chat, memory, and client pairing) inside a foreground service. Coding agent CLIs run on paired macOS/Linux peers.",
                            fontSize = 13.sp,
                            color = colors.inkMuted
                        )
                        OutlinedTextField(
                            value = portInput,
                            onValueChange = { portInput = it.filter { ch -> ch.isDigit() } },
                            label = { Text("Listen port") },
                            singleLine = true,
                            modifier = Modifier.fillMaxWidth()
                        )
                        when (val st = serverState) {
                            is LocalServerState.Running -> {
                                Text(
                                    text = "Running on ${st.lanOrigin}",
                                    fontWeight = FontWeight.SemiBold,
                                    color = colors.accent
                                )
                                Text(
                                    text = "Pairing URI for other clients:\n${st.pairUri}",
                                    fontSize = 12.sp,
                                    color = colors.inkMuted
                                )
                                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                    SecondaryLinkButton(
                                        text = "Copy Pair URI",
                                        onClick = {
                                            clipboard.setText(AnnotatedString(st.pairUri))
                                            statusNotice = "Copied pairing URI"
                                        }
                                    )
                                    ActionPill(
                                        text = "Connect This App",
                                        enabled = !busy,
                                        onClick = {
                                            busy = true
                                            errorMessage = null
                                            scope.launch {
                                                try {
                                                    val localOrigin = "http://127.0.0.1:${st.port}"
                                                    val pairCode = st.pairUri.substringAfter("code=", "")
                                                    instanceRepo.addInstance("Android Hub", localOrigin)
                                                    val client = HarnessApiClient(
                                                        baseUrl = localOrigin,
                                                        tokenProvider = { null },
                                                        signerProvider = { deviceKeySigner }
                                                    )
                                                    val token = withContext(Dispatchers.IO) {
                                                        val opt = client.pairOptions(pairCode, "This Android Device")
                                                        val payload = DeviceKeySigner.buildPairPayload(
                                                            rpOrigin = opt.rpOrigin ?: localOrigin,
                                                            challengeId = opt.challengeId,
                                                            nonce = opt.nonce
                                                        )
                                                        val sig = deviceKeySigner.sign(payload)
                                                        client.pairVerify(
                                                            MobilePairVerifyBody(
                                                                challengeId = opt.challengeId,
                                                                code = pairCode,
                                                                deviceName = "This Android Device",
                                                                platform = "android",
                                                                publicKeySpki = deviceKeySigner.getPublicKeySpki(),
                                                                signature = sig
                                                            )
                                                        ).token
                                                    }
                                                    val authed = HarnessApiClient(
                                                        baseUrl = localOrigin,
                                                        tokenProvider = { token },
                                                        signerProvider = { deviceKeySigner }
                                                    )
                                                    val me = withContext(Dispatchers.IO) { authed.getMe() }
                                                    sessionRepo.authenticate(token, me)
                                                } catch (e: CancellationException) {
                                                    throw e
                                                } catch (e: Exception) {
                                                    errorMessage = e.message ?: "Failed to pair local Android hub"
                                                } finally {
                                                    busy = false
                                                }
                                            }
                                        }
                                    )
                                }
                                SecondaryLinkButton(
                                    text = "Stop Server",
                                    onClick = { HarnessServerService.stop(context) }
                                )
                            }
                            is LocalServerState.Error -> {
                                Text(text = st.message, color = colors.danger)
                                ActionPill(
                                    text = "Retry Start Server",
                                    onClick = {
                                        val port = portInput.toIntOrNull()?.coerceIn(1024, 65535) ?: 4100
                                        HarnessServerService.start(context, port)
                                    }
                                )
                            }
                            LocalServerState.Stopped -> {
                                ActionPill(
                                    text = "Start Android Server Service",
                                    onClick = {
                                        val port = portInput.toIntOrNull()?.coerceIn(1024, 65535) ?: 4100
                                        HarnessServerService.start(context, port)
                                        statusNotice = "Starting Harness server on port $port..."
                                    }
                                )
                            }
                        }
                    }
                }
            }
            AndroidOnboardingMode.INSTALL_OTHER -> {
                val active = ANDROID_PLATFORM_GUIDES.first { it.key == selectedGuideKey }
                RaisedCard(modifier = Modifier.fillMaxWidth()) {
                    Column(
                        modifier = Modifier.padding(16.dp),
                        verticalArrangement = Arrangement.spacedBy(10.dp)
                    ) {
                        Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                            ANDROID_PLATFORM_GUIDES.forEach { g ->
                                SecondaryLinkButton(
                                    text = g.key.uppercase(),
                                    onClick = { selectedGuideKey = g.key }
                                )
                            }
                        }
                        Text(active.label, fontWeight = FontWeight.SemiBold, color = colors.ink)
                        Text(active.note, fontSize = 13.sp, color = colors.inkMuted)
                        Text(
                            text = "Install:\n${active.installCmd}\n\nService:\n${active.serviceCmd}",
                            fontSize = 12.sp,
                            color = colors.ink,
                            modifier = Modifier
                                .fillMaxWidth()
                                .border(1.dp, colors.border, RoundedCornerShape(8.dp))
                                .padding(10.dp)
                        )
                        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                            SecondaryLinkButton(
                                text = "Copy Commands",
                                onClick = {
                                    clipboard.setText(AnnotatedString("${active.installCmd}\n${active.serviceCmd}"))
                                    statusNotice = "Copied ${active.label} commands"
                                }
                            )
                            ActionPill(
                                text = "Scan QR to Connect",
                                onClick = { onConnectExisting() }
                            )
                        }
                    }
                }
            }
            AndroidOnboardingMode.CONNECT_EXISTING -> onConnectExisting()
        }

        Spacer(modifier = Modifier.height(8.dp))
        SecondaryLinkButton(
            text = "Already have a server? Connect or Scan QR",
            onClick = onConnectExisting
        )
    }
}
