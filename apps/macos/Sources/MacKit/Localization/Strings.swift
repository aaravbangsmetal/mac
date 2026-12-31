import Foundation

/// Every user-facing string the app can show.
///
/// Cases are grouped by area and prefixed with it (`phase…`, `action…`,
/// `settings…`). The raw value is the case name, which is what appears in
/// check failures; never rename a case without updating its tables and call
/// sites. Values may contain printf-style `%@` and `%d` placeholders, which
/// every translation must preserve.
public enum L10nKey: String, CaseIterable, Sendable {
    // App
    case appName
    case appTagline

    // Notch phases
    case phaseIdle
    case phaseListening
    case phaseThinking
    case phaseActing
    case phaseSpeaking
    case phaseDone
    case phaseFailed

    // Shared actions
    case actionStop
    case actionAllow
    case actionDeny
    case actionOpenSettings
    case actionNext
    case actionBack
    case actionFinish
    case actionRefresh
    case actionClose
    case actionCancel
    case actionSave
    case actionCopy
    case actionOK

    // Step labels shown while acting
    case stepReadingScreen
    case stepOpeningApp
    case stepTyping
    case stepClicking
    case stepScrolling
    case stepWaiting
    case stepTakingScreenshot
    case stepMovingPointer
    case stepPressingKeys
    case stepProgress

    // Errors and notices
    case errorMissingAPIKey
    case errorAddAPIKey
    case errorProvider
    case errorTimeout
    case errorUnreachable
    case errorMaxSteps
    case errorCancelled
    case errorTurnFailed

    // Menu bar
    case menuStartSession
    case menuStopSession
    case menuTypeToMac
    case menuSettings
    case menuWelcome
    case menuCheckForUpdates
    case menuQuit

    // Settings tabs
    case settingsTabGeneral
    case settingsTabBrains
    case settingsTabVoice
    case settingsTabPermissions
    case settingsTabAbout

    // Settings labels and descriptions
    case settingsProvider
    case settingsBaseURL
    case settingsModel
    case settingsAPIKey
    case settingsSaveKey
    case settingsKeySaved
    case settingsNoKey
    case settingsSpeakAnswers
    case settingsSpeakAnswersDescription
    case settingsShowNotch
    case settingsStartAtLogin
    case settingsLanguage
    case settingsInterfaceLanguage
    case settingsToolActivity
    case settingsRecordToolActivity
    case settingsToolActivityRetention
    case settingsReplyLanguage
    case settingsLoginEnabled
    case settingsLoginNeedsApproval
    case settingsLoginDisabled
    case settingsLoginUnavailable
    case settingsLoginUpdateFailed
    case settingsShortcut
    case settingsSessionShortcut
    case settingsSessionShortcutKeys

    // Permission states
    case permissionGranted
    case permissionNotGranted
    case permissionDenied
    case permissionNotDetermined

    // Permission names
    case permissionAccessibility
    case permissionScreenRecording
    case permissionMicrophone
    case permissionSpeechRecognition

    // Permission summaries
    case permissionAccessibilitySummary
    case permissionScreenRecordingSummary
    case permissionMicrophoneSummary
    case permissionSpeechRecognitionSummary

    // About
    case aboutDescription
    case aboutPrivacy
    case aboutVersion
    case aboutPrivacyTitle

    // Onboarding
    case onboardingWelcomeTitle
    case onboardingWelcomeBody
    case onboardingPermissionsTitle
    case onboardingPermissionsBody
    case onboardingBrainTitle
    case onboardingBrainBody
    case onboardingReadyTitle
    case onboardingReadyBody
    case onboardingStart

    // Voice
    case voiceListening
    case voiceSayHeyMac
    case voiceUnavailable
    case voiceMicrophoneNeeded
    case voiceSpeechRecognitionNeeded

    // Notices
    case noticeCopied
    case noticeDone
    case noticeSomethingWentWrong
}

/// Translation tables keyed by language. Internal so `L10n` can resolve and
/// audit them; UI code always goes through `L10n`.
enum L10nTables {
    nonisolated static let all: [AppLanguage: [L10nKey: String]] = [
        .english: english,
        .hindi: hindi,
        .spanish: spanish,
        .french: french,
        .german: german,
        .japanese: japanese,
        .chineseSimplified: chineseSimplified,
        .portugueseBrazil: portugueseBrazil,
    ]

    nonisolated static let english: [L10nKey: String] = [
        .appName: "Mac",
        .appTagline: "A quiet assistant that uses your Mac for you.",

        .phaseIdle: "Idle",
        .phaseListening: "Listening",
        .phaseThinking: "Thinking",
        .phaseActing: "Acting",
        .phaseSpeaking: "Speaking",
        .phaseDone: "Done",
        .phaseFailed: "Failed",

        .actionStop: "Stop",
        .actionAllow: "Allow",
        .actionDeny: "Deny",
        .actionOpenSettings: "Open Settings",
        .actionNext: "Next",
        .actionBack: "Back",
        .actionFinish: "Finish",
        .actionRefresh: "Refresh",
        .actionClose: "Close",
        .actionCancel: "Cancel",
        .actionSave: "Save",
        .actionCopy: "Copy",
        .actionOK: "OK",

        .stepReadingScreen: "Reading the screen",
        .stepOpeningApp: "Opening an app",
        .stepTyping: "Typing",
        .stepClicking: "Clicking",
        .stepScrolling: "Scrolling",
        .stepWaiting: "Waiting",
        .stepTakingScreenshot: "Taking a screenshot",
        .stepMovingPointer: "Moving the pointer",
        .stepPressingKeys: "Pressing keys",
        .stepProgress: "Step %d",

        .errorMissingAPIKey: "Missing API key",
        .errorAddAPIKey: "Add an API key in Settings › Brains",
        .errorProvider: "Provider error",
        .errorTimeout: "Request timed out",
        .errorUnreachable: "Could not reach the provider",
        .errorMaxSteps: "The model looped too many steps",
        .errorCancelled: "Cancelled",
        .errorTurnFailed: "Turn failed",

        .menuStartSession: "Start Session",
        .menuStopSession: "Stop Session",
        .menuTypeToMac: "Type to Mac…",
        .menuSettings: "Settings…",
        .menuWelcome: "Welcome…",
        .menuCheckForUpdates: "Check for Updates…",
        .menuQuit: "Quit Mac",

        .settingsTabGeneral: "General",
        .settingsTabBrains: "Brains",
        .settingsTabVoice: "Voice",
        .settingsTabPermissions: "Permissions",
        .settingsTabAbout: "About",

        .settingsProvider: "Provider",
        .settingsBaseURL: "Base URL",
        .settingsModel: "Model",
        .settingsAPIKey: "API key",
        .settingsSaveKey: "Save Key",
        .settingsKeySaved: "Saved in Keychain",
        .settingsNoKey: "No key saved",
        .settingsSpeakAnswers: "Speak answers",
        .settingsSpeakAnswersDescription: "Read answers aloud when a turn finishes.",
        .settingsShowNotch: "Show notch while idle",
        .settingsStartAtLogin: "Start at login",
        .settingsLanguage: "Language",
        .settingsInterfaceLanguage: "Interface language",
        .settingsToolActivity: "Tool Activity",
        .settingsRecordToolActivity: "Record tool activity",
        .settingsToolActivityRetention: "Keeps IDs, durations, and result codes until you turn it off or quit.",
        .settingsReplyLanguage: "Reply language",
        .settingsLoginEnabled: "Mac opens at login.",
        .settingsLoginNeedsApproval: "Allow Mac in System Settings › General › Login Items.",
        .settingsLoginDisabled: "Mac does not open at login.",
        .settingsLoginUnavailable: "Login item is unavailable for this build.",
        .settingsLoginUpdateFailed: "Could not update the login item. You can change it in System Settings › General › Login Items.",
        .settingsShortcut: "Shortcut",
        .settingsSessionShortcut: "Start or stop a session",
        .settingsSessionShortcutKeys: "⌃⌥Space",

        .permissionGranted: "Granted",
        .permissionNotGranted: "Not granted",
        .permissionDenied: "Denied",
        .permissionNotDetermined: "Not determined",

        .permissionAccessibility: "Accessibility",
        .permissionScreenRecording: "Screen Recording",
        .permissionMicrophone: "Microphone",
        .permissionSpeechRecognition: "Speech Recognition",

        .permissionAccessibilitySummary: "Lets Mac read the screen and control apps for you.",
        .permissionScreenRecordingSummary: "Lets Mac see what is on screen when text alone isn't enough.",
        .permissionMicrophoneSummary: "Lets Mac hear what you say.",
        .permissionSpeechRecognitionSummary: "Turns your speech into text.",

        .aboutDescription: "Mac lives in your notch and uses your computer for you, quietly and natively.",
        .aboutPrivacy: "Keys stay in the Keychain and go only to the provider you choose. Screen content, speech and replies are never logged.",
        .aboutVersion: "Version %@",
        .aboutPrivacyTitle: "Privacy",

        .onboardingWelcomeTitle: "Welcome to Mac",
        .onboardingWelcomeBody: "Mac lives in your notch and uses your computer for you. Press ⌃⌥ and say what you need.",
        .onboardingPermissionsTitle: "Permissions",
        .onboardingPermissionsBody: "Mac needs a few system permissions to see the screen and hear you. You can change these later in System Settings.",
        .onboardingBrainTitle: "Choose a brain",
        .onboardingBrainBody: "Pick a provider, paste an API key and choose a model. The key is stored only in your Keychain.",
        .onboardingReadyTitle: "You're ready",
        .onboardingReadyBody: "Mac is ready. Press ⌃⌥ or click the menu bar icon to begin.",
        .onboardingStart: "Start using Mac",

        .voiceListening: "Listening…",
        .voiceSayHeyMac: "Say “Hey Mac”",
        .voiceUnavailable: "Voice unavailable",
        .voiceMicrophoneNeeded: "Microphone permission needed",
        .voiceSpeechRecognitionNeeded: "Speech recognition permission needed",

        .noticeCopied: "Copied",
        .noticeDone: "Done",
        .noticeSomethingWentWrong: "Something went wrong",
    ]

    nonisolated static let hindi: [L10nKey: String] = [
        .appName: "Mac",
        .appTagline: "एक शांत सहायक जो आपके Mac को आपके लिए चलाता है।",

        .phaseIdle: "निष्क्रिय",
        .phaseListening: "सुन रहा है",
        .phaseThinking: "सोच रहा है",
        .phaseActing: "काम कर रहा है",
        .phaseSpeaking: "बोल रहा है",
        .phaseDone: "पूरा हुआ",
        .phaseFailed: "विफल",

        .actionStop: "रोकें",
        .actionAllow: "अनुमति दें",
        .actionDeny: "मना करें",
        .actionOpenSettings: "सेटिंग्स खोलें",
        .actionNext: "आगे",
        .actionBack: "पीछे",
        .actionFinish: "समाप्त करें",
        .actionRefresh: "रीफ़्रेश करें",
        .actionClose: "बंद करें",
        .actionCancel: "रद्द करें",
        .actionSave: "सहेजें",
        .actionCopy: "कॉपी करें",
        .actionOK: "ठीक है",

        .stepReadingScreen: "स्क्रीन पढ़ रहा है",
        .stepOpeningApp: "ऐप खोल रहा है",
        .stepTyping: "टाइप कर रहा है",
        .stepClicking: "क्लिक कर रहा है",
        .stepScrolling: "स्क्रॉल कर रहा है",
        .stepWaiting: "प्रतीक्षा कर रहा है",
        .stepTakingScreenshot: "स्क्रीनशॉट ले रहा है",
        .stepMovingPointer: "पॉइंटर ले जा रहा है",
        .stepPressingKeys: "कुंजियाँ दबा रहा है",
        .stepProgress: "चरण %d",

        .errorMissingAPIKey: "API कुंजी नहीं मिली",
        .errorAddAPIKey: "सेटिंग्स › दिमाग़ में API कुंजी जोड़ें",
        .errorProvider: "प्रदाता में त्रुटि",
        .errorTimeout: "अनुरोध का समय समाप्त",
        .errorUnreachable: "प्रदाता तक पहुँचा नहीं जा सका",
        .errorMaxSteps: "मॉडल बहुत अधिक चरणों तक लूप करता रहा",
        .errorCancelled: "रद्द किया गया",
        .errorTurnFailed: "टर्न विफल रहा",

        .menuStartSession: "सत्र शुरू करें",
        .menuStopSession: "सत्र रोकें",
        .menuTypeToMac: "Mac पर टाइप करें…",
        .menuSettings: "सेटिंग्स…",
        .menuWelcome: "स्वागत…",
        .menuCheckForUpdates: "अपडेट जाँचें…",
        .menuQuit: "Mac से बाहर निकलें",

        .settingsTabGeneral: "सामान्य",
        .settingsTabBrains: "दिमाग़",
        .settingsTabVoice: "आवाज़",
        .settingsTabPermissions: "अनुमतियाँ",
        .settingsTabAbout: "परिचय",

        .settingsProvider: "प्रदाता",
        .settingsBaseURL: "बेस URL",
        .settingsModel: "मॉडल",
        .settingsAPIKey: "API कुंजी",
        .settingsSaveKey: "कुंजी सहेजें",
        .settingsKeySaved: "कीचेन में सहेजी गई",
        .settingsNoKey: "कोई कुंजी सहेजी नहीं गई",
        .settingsSpeakAnswers: "जवाब बोलें",
        .settingsSpeakAnswersDescription: "टर्न पूरा होने पर जवाब ज़ोर से पढ़ें।",
        .settingsShowNotch: "निष्क्रिय रहने पर नॉच दिखाएँ",
        .settingsStartAtLogin: "लॉगिन पर शुरू करें",
        .settingsLanguage: "भाषा",
        .settingsInterfaceLanguage: "इंटरफ़ेस की भाषा",
        .settingsToolActivity: "टूल गतिविधि",
        .settingsRecordToolActivity: "टूल गतिविधि दर्ज करें",
        .settingsToolActivityRetention: "बंद करने या ऐप छोड़ने तक आईडी, अवधि और नतीजे के कोड रखता है।",
        .settingsReplyLanguage: "जवाब की भाषा",
        .settingsLoginEnabled: "Mac लॉगिन पर खुलता है।",
        .settingsLoginNeedsApproval: "सिस्टम सेटिंग्स › सामान्य › लॉगिन आइटम में Mac को अनुमति दें।",
        .settingsLoginDisabled: "Mac लॉगिन पर नहीं खुलता है।",
        .settingsLoginUnavailable: "इस बिल्ड में लॉगिन आइटम उपलब्ध नहीं है।",
        .settingsLoginUpdateFailed: "लॉगिन आइटम अपडेट नहीं हो सका। इसे सिस्टम सेटिंग्स › सामान्य › लॉगिन आइटम में बदलें।",
        .settingsShortcut: "शॉर्टकट",
        .settingsSessionShortcut: "सत्र शुरू या बंद करें",
        .settingsSessionShortcutKeys: "⌃⌥स्पेस",

        .permissionGranted: "दी गई",
        .permissionNotGranted: "नहीं दी गई",
        .permissionDenied: "अस्वीकृत",
        .permissionNotDetermined: "तय नहीं",

        .permissionAccessibility: "एक्सेसिबिलिटी",
        .permissionScreenRecording: "स्क्रीन रिकॉर्डिंग",
        .permissionMicrophone: "माइक्रोफ़ोन",
        .permissionSpeechRecognition: "वाक् पहचान",

        .permissionAccessibilitySummary: "Mac को स्क्रीन पढ़ने और आपके लिए ऐप चलाने देता है।",
        .permissionScreenRecordingSummary: "जब सिर्फ़ टेक्स्ट काफ़ी न हो, तब Mac को स्क्रीन देखने देता है।",
        .permissionMicrophoneSummary: "Mac को आपकी बात सुनने देता है।",
        .permissionSpeechRecognitionSummary: "आपकी बात को टेक्स्ट में बदलता है।",

        .aboutDescription: "Mac आपकी नॉच में रहता है और चुपचाप, नेटिव तरीके से आपका कंप्यूटर आपके लिए चलाता है।",
        .aboutPrivacy: "कुंजियाँ कीचेन में रहती हैं और सिर्फ़ आपके चुने प्रदाता के पास जाती हैं। स्क्रीन सामग्री, बोली और जवाब कभी लॉग नहीं होते।",
        .aboutVersion: "संस्करण %@",
        .aboutPrivacyTitle: "निजता",

        .onboardingWelcomeTitle: "Mac में आपका स्वागत है",
        .onboardingWelcomeBody: "Mac आपकी नॉच में रहता है और आपका कंप्यूटर आपके लिए चलाता है। ⌃⌥ दबाएँ और बताएँ कि आपको क्या चाहिए।",
        .onboardingPermissionsTitle: "अनुमतियाँ",
        .onboardingPermissionsBody: "स्क्रीन देखने और आपको सुनने के लिए Mac को कुछ सिस्टम अनुमतियाँ चाहिए। इन्हें आप बाद में सिस्टम सेटिंग्स में बदल सकते हैं।",
        .onboardingBrainTitle: "दिमाग़ चुनें",
        .onboardingBrainBody: "प्रदाता चुनें, API कुंजी चिपकाएँ और मॉडल चुनें। कुंजी सिर्फ़ आपकी कीचेन में सहेजी जाती है।",
        .onboardingReadyTitle: "आप तैयार हैं",
        .onboardingReadyBody: "Mac तैयार है। शुरू करने के लिए ⌃⌥ दबाएँ या मेन्यू बार आइकन पर क्लिक करें।",
        .onboardingStart: "Mac का उपयोग शुरू करें",

        .voiceListening: "सुन रहा है…",
        .voiceSayHeyMac: "“Hey Mac” कहें",
        .voiceUnavailable: "आवाज़ उपलब्ध नहीं",
        .voiceMicrophoneNeeded: "माइक्रोफ़ोन की अनुमति चाहिए",
        .voiceSpeechRecognitionNeeded: "वाक् पहचान की अनुमति चाहिए",

        .noticeCopied: "कॉपी हो गया",
        .noticeDone: "हो गया",
        .noticeSomethingWentWrong: "कुछ गलत हो गया",
    ]

    nonisolated static let spanish: [L10nKey: String] = [
        .appName: "Mac",
        .appTagline: "Un asistente discreto que usa tu Mac por ti.",

        .phaseIdle: "Inactivo",
        .phaseListening: "Escuchando",
        .phaseThinking: "Pensando",
        .phaseActing: "Actuando",
        .phaseSpeaking: "Hablando",
        .phaseDone: "Listo",
        .phaseFailed: "Error",

        .actionStop: "Detener",
        .actionAllow: "Permitir",
        .actionDeny: "Denegar",
        .actionOpenSettings: "Abrir Ajustes",
        .actionNext: "Siguiente",
        .actionBack: "Atrás",
        .actionFinish: "Finalizar",
        .actionRefresh: "Actualizar",
        .actionClose: "Cerrar",
        .actionCancel: "Cancelar",
        .actionSave: "Guardar",
        .actionCopy: "Copiar",
        .actionOK: "Aceptar",

        .stepReadingScreen: "Leyendo la pantalla",
        .stepOpeningApp: "Abriendo una app",
        .stepTyping: "Escribiendo",
        .stepClicking: "Haciendo clic",
        .stepScrolling: "Desplazando",
        .stepWaiting: "Esperando",
        .stepTakingScreenshot: "Tomando una captura de pantalla",
        .stepMovingPointer: "Moviendo el puntero",
        .stepPressingKeys: "Pulsando teclas",
        .stepProgress: "Paso %d",

        .errorMissingAPIKey: "Falta la clave de API",
        .errorAddAPIKey: "Añade una clave de API en Ajustes › Cerebros",
        .errorProvider: "Error del proveedor",
        .errorTimeout: "La solicitud agotó el tiempo de espera",
        .errorUnreachable: "No se pudo conectar con el proveedor",
        .errorMaxSteps: "El modelo repitió demasiados pasos",
        .errorCancelled: "Cancelado",
        .errorTurnFailed: "El turno falló",

        .menuStartSession: "Iniciar sesión",
        .menuStopSession: "Detener sesión",
        .menuTypeToMac: "Escribir a Mac…",
        .menuSettings: "Ajustes…",
        .menuWelcome: "Bienvenida…",
        .menuCheckForUpdates: "Buscar actualizaciones…",
        .menuQuit: "Salir de Mac",

        .settingsTabGeneral: "General",
        .settingsTabBrains: "Cerebros",
        .settingsTabVoice: "Voz",
        .settingsTabPermissions: "Permisos",
        .settingsTabAbout: "Acerca de",

        .settingsProvider: "Proveedor",
        .settingsBaseURL: "URL base",
        .settingsModel: "Modelo",
        .settingsAPIKey: "Clave de API",
        .settingsSaveKey: "Guardar clave",
        .settingsKeySaved: "Guardada en el Llavero",
        .settingsNoKey: "No hay ninguna clave guardada",
        .settingsSpeakAnswers: "Leer respuestas en voz alta",
        .settingsSpeakAnswersDescription: "Lee las respuestas en voz alta al terminar un turno.",
        .settingsShowNotch: "Mostrar la muesca cuando esté inactivo",
        .settingsStartAtLogin: "Abrir al iniciar sesión",
        .settingsLanguage: "Idioma",
        .settingsInterfaceLanguage: "Idioma de la interfaz",
        .settingsToolActivity: "Actividad de herramientas",
        .settingsRecordToolActivity: "Registrar la actividad",
        .settingsToolActivityRetention: "Conserva los ID, las duraciones y los códigos de resultado hasta que desactives la opción o cierres la app.",
        .settingsReplyLanguage: "Idioma de respuesta",
        .settingsLoginEnabled: "Mac se abre al iniciar sesión.",
        .settingsLoginNeedsApproval: "Permite Mac en Ajustes del Sistema › General › Ítems de inicio de sesión.",
        .settingsLoginDisabled: "Mac no se abre al iniciar sesión.",
        .settingsLoginUnavailable: "El ítem de inicio de sesión no está disponible en esta compilación.",
        .settingsLoginUpdateFailed: "No se pudo actualizar el ítem de inicio de sesión. Puedes cambiarlo en Ajustes del Sistema › General › Ítems de inicio de sesión.",
        .settingsShortcut: "Atajo",
        .settingsSessionShortcut: "Iniciar o detener una sesión",
        .settingsSessionShortcutKeys: "⌃⌥Espacio",

        .permissionGranted: "Concedido",
        .permissionNotGranted: "No concedido",
        .permissionDenied: "Denegado",
        .permissionNotDetermined: "No determinado",

        .permissionAccessibility: "Accesibilidad",
        .permissionScreenRecording: "Grabación de pantalla",
        .permissionMicrophone: "Micrófono",
        .permissionSpeechRecognition: "Reconocimiento de voz",

        .permissionAccessibilitySummary: "Permite a Mac leer la pantalla y controlar apps por ti.",
        .permissionScreenRecordingSummary: "Permite a Mac ver lo que hay en pantalla cuando el texto no basta.",
        .permissionMicrophoneSummary: "Permite a Mac oír lo que dices.",
        .permissionSpeechRecognitionSummary: "Convierte lo que dices en texto.",

        .aboutDescription: "Mac vive en tu muesca y usa tu equipo por ti, de forma discreta y nativa.",
        .aboutPrivacy: "Las claves se guardan en el Llavero y solo se envían al proveedor que elijas. El contenido de la pantalla, el habla y las respuestas nunca se registran.",
        .aboutVersion: "Versión %@",
        .aboutPrivacyTitle: "Privacidad",

        .onboardingWelcomeTitle: "Te damos la bienvenida a Mac",
        .onboardingWelcomeBody: "Mac vive en tu muesca y usa tu equipo por ti. Pulsa ⌃⌥ y di lo que necesitas.",
        .onboardingPermissionsTitle: "Permisos",
        .onboardingPermissionsBody: "Mac necesita algunos permisos del sistema para ver la pantalla y oírte. Puedes cambiarlos más tarde en Ajustes del Sistema.",
        .onboardingBrainTitle: "Elige un cerebro",
        .onboardingBrainBody: "Elige un proveedor, pega una clave de API y selecciona un modelo. La clave solo se guarda en tu Llavero.",
        .onboardingReadyTitle: "Todo listo",
        .onboardingReadyBody: "Mac está listo. Pulsa ⌃⌥ o haz clic en el icono de la barra de menús para empezar.",
        .onboardingStart: "Empezar a usar Mac",

        .voiceListening: "Escuchando…",
        .voiceSayHeyMac: "Di «Hey Mac»",
        .voiceUnavailable: "Voz no disponible",
        .voiceMicrophoneNeeded: "Se necesita permiso para el micrófono",
        .voiceSpeechRecognitionNeeded: "Se necesita permiso para el reconocimiento de voz",

        .noticeCopied: "Copiado",
        .noticeDone: "Hecho",
        .noticeSomethingWentWrong: "Algo salió mal",
    ]

    nonisolated static let french: [L10nKey: String] = [
        .appName: "Mac",
        .appTagline: "Un assistant discret qui utilise votre Mac pour vous.",

        .phaseIdle: "Inactif",
        .phaseListening: "Écoute",
        .phaseThinking: "Réflexion",
        .phaseActing: "Action",
        .phaseSpeaking: "Parle",
        .phaseDone: "Terminé",
        .phaseFailed: "Échec",

        .actionStop: "Arrêter",
        .actionAllow: "Autoriser",
        .actionDeny: "Refuser",
        .actionOpenSettings: "Ouvrir les Réglages",
        .actionNext: "Suivant",
        .actionBack: "Retour",
        .actionFinish: "Terminer",
        .actionRefresh: "Actualiser",
        .actionClose: "Fermer",
        .actionCancel: "Annuler",
        .actionSave: "Enregistrer",
        .actionCopy: "Copier",
        .actionOK: "OK",

        .stepReadingScreen: "Lecture de l’écran",
        .stepOpeningApp: "Ouverture d’une app",
        .stepTyping: "Saisie de texte",
        .stepClicking: "Clic",
        .stepScrolling: "Défilement",
        .stepWaiting: "Attente",
        .stepTakingScreenshot: "Capture d’écran",
        .stepMovingPointer: "Déplacement du pointeur",
        .stepPressingKeys: "Appui sur des touches",
        .stepProgress: "Étape %d",

        .errorMissingAPIKey: "Clé d’API manquante",
        .errorAddAPIKey: "Ajoutez une clé d’API dans Réglages › Cerveaux",
        .errorProvider: "Erreur du fournisseur",
        .errorTimeout: "La requête a expiré",
        .errorUnreachable: "Impossible de joindre le fournisseur",
        .errorMaxSteps: "Le modèle a bouclé trop d’étapes",
        .errorCancelled: "Annulé",
        .errorTurnFailed: "Échec du tour",

        .menuStartSession: "Démarrer la session",
        .menuStopSession: "Arrêter la session",
        .menuTypeToMac: "Écrire à Mac…",
        .menuSettings: "Réglages…",
        .menuWelcome: "Bienvenue…",
        .menuCheckForUpdates: "Rechercher les mises à jour…",
        .menuQuit: "Quitter Mac",

        .settingsTabGeneral: "Général",
        .settingsTabBrains: "Cerveaux",
        .settingsTabVoice: "Voix",
        .settingsTabPermissions: "Autorisations",
        .settingsTabAbout: "À propos",

        .settingsProvider: "Fournisseur",
        .settingsBaseURL: "URL de base",
        .settingsModel: "Modèle",
        .settingsAPIKey: "Clé d’API",
        .settingsSaveKey: "Enregistrer la clé",
        .settingsKeySaved: "Enregistrée dans le Trousseau",
        .settingsNoKey: "Aucune clé enregistrée",
        .settingsSpeakAnswers: "Lire les réponses à voix haute",
        .settingsSpeakAnswersDescription: "Lit les réponses à voix haute à la fin d’un tour.",
        .settingsShowNotch: "Afficher l’encoche au repos",
        .settingsStartAtLogin: "Ouvrir à l’ouverture de session",
        .settingsLanguage: "Langue",
        .settingsInterfaceLanguage: "Langue de l’interface",
        .settingsToolActivity: "Activité des outils",
        .settingsRecordToolActivity: "Enregistrer l’activité",
        .settingsToolActivityRetention: "Conserve les identifiants, durées et codes de résultat jusqu’à la désactivation ou la fermeture de l’app.",
        .settingsReplyLanguage: "Langue des réponses",
        .settingsLoginEnabled: "Mac s’ouvre à l’ouverture de session.",
        .settingsLoginNeedsApproval: "Autorisez Mac dans Réglages Système › Général › Ouverture.",
        .settingsLoginDisabled: "Mac ne s’ouvre pas à l’ouverture de session.",
        .settingsLoginUnavailable: "L’élément d’ouverture est indisponible dans cette version.",
        .settingsLoginUpdateFailed: "Impossible de mettre à jour l’élément d’ouverture. Vous pouvez le modifier dans Réglages Système › Général › Ouverture.",
        .settingsShortcut: "Raccourci",
        .settingsSessionShortcut: "Démarrer ou arrêter une session",
        .settingsSessionShortcutKeys: "⌃⌥Espace",

        .permissionGranted: "Accordée",
        .permissionNotGranted: "Non accordée",
        .permissionDenied: "Refusée",
        .permissionNotDetermined: "Non déterminée",

        .permissionAccessibility: "Accessibilité",
        .permissionScreenRecording: "Enregistrement de l’écran",
        .permissionMicrophone: "Micro",
        .permissionSpeechRecognition: "Reconnaissance vocale",

        .permissionAccessibilitySummary: "Permet à Mac de lire l’écran et de piloter des apps pour vous.",
        .permissionScreenRecordingSummary: "Permet à Mac de voir l’écran quand le texte seul ne suffit pas.",
        .permissionMicrophoneSummary: "Permet à Mac d’entendre ce que vous dites.",
        .permissionSpeechRecognitionSummary: "Transcrit ce que vous dites en texte.",

        .aboutDescription: "Mac vit dans votre encoche et utilise votre ordinateur pour vous, discrètement et nativement.",
        .aboutPrivacy: "Les clés restent dans le Trousseau et ne vont qu’au fournisseur choisi. Le contenu de l’écran, la parole et les réponses ne sont jamais journalisés.",
        .aboutVersion: "Version %@",
        .aboutPrivacyTitle: "Confidentialité",

        .onboardingWelcomeTitle: "Bienvenue dans Mac",
        .onboardingWelcomeBody: "Mac vit dans votre encoche et utilise votre ordinateur pour vous. Appuyez sur ⌃⌥ et dites ce dont vous avez besoin.",
        .onboardingPermissionsTitle: "Autorisations",
        .onboardingPermissionsBody: "Mac a besoin de quelques autorisations système pour voir l’écran et vous entendre. Vous pourrez les modifier plus tard dans Réglages Système.",
        .onboardingBrainTitle: "Choisissez un cerveau",
        .onboardingBrainBody: "Choisissez un fournisseur, collez une clé d’API et sélectionnez un modèle. La clé est enregistrée uniquement dans votre Trousseau.",
        .onboardingReadyTitle: "Tout est prêt",
        .onboardingReadyBody: "Mac est prêt. Appuyez sur ⌃⌥ ou cliquez sur l’icône de la barre des menus pour commencer.",
        .onboardingStart: "Commencer avec Mac",

        .voiceListening: "Écoute…",
        .voiceSayHeyMac: "Dites « Hey Mac »",
        .voiceUnavailable: "Voix indisponible",
        .voiceMicrophoneNeeded: "Autorisation du micro requise",
        .voiceSpeechRecognitionNeeded: "Autorisation de reconnaissance vocale requise",

        .noticeCopied: "Copié",
        .noticeDone: "Terminé",
        .noticeSomethingWentWrong: "Un problème est survenu",
    ]

    nonisolated static let german: [L10nKey: String] = [
        .appName: "Mac",
        .appTagline: "Ein ruhiger Assistent, der Ihren Mac für Sie bedient.",

        .phaseIdle: "Inaktiv",
        .phaseListening: "Hört zu",
        .phaseThinking: "Denkt nach",
        .phaseActing: "Handelt",
        .phaseSpeaking: "Spricht",
        .phaseDone: "Fertig",
        .phaseFailed: "Fehlgeschlagen",

        .actionStop: "Stopp",
        .actionAllow: "Erlauben",
        .actionDeny: "Ablehnen",
        .actionOpenSettings: "Einstellungen öffnen",
        .actionNext: "Weiter",
        .actionBack: "Zurück",
        .actionFinish: "Fertigstellen",
        .actionRefresh: "Aktualisieren",
        .actionClose: "Schließen",
        .actionCancel: "Abbrechen",
        .actionSave: "Speichern",
        .actionCopy: "Kopieren",
        .actionOK: "OK",

        .stepReadingScreen: "Bildschirm wird gelesen",
        .stepOpeningApp: "App wird geöffnet",
        .stepTyping: "Tippen",
        .stepClicking: "Klicken",
        .stepScrolling: "Scrollen",
        .stepWaiting: "Warten",
        .stepTakingScreenshot: "Screenshot wird aufgenommen",
        .stepMovingPointer: "Zeiger wird bewegt",
        .stepPressingKeys: "Tasten werden gedrückt",
        .stepProgress: "Schritt %d",

        .errorMissingAPIKey: "API-Schlüssel fehlt",
        .errorAddAPIKey: "Fügen Sie in Einstellungen › Gehirne einen API-Schlüssel hinzu",
        .errorProvider: "Anbieterfehler",
        .errorTimeout: "Zeitüberschreitung bei der Anfrage",
        .errorUnreachable: "Anbieter nicht erreichbar",
        .errorMaxSteps: "Das Modell hat zu viele Schritte wiederholt",
        .errorCancelled: "Abgebrochen",
        .errorTurnFailed: "Durchlauf fehlgeschlagen",

        .menuStartSession: "Sitzung starten",
        .menuStopSession: "Sitzung stoppen",
        .menuTypeToMac: "An Mac schreiben…",
        .menuSettings: "Einstellungen…",
        .menuWelcome: "Willkommen…",
        .menuCheckForUpdates: "Nach Updates suchen…",
        .menuQuit: "Mac beenden",

        .settingsTabGeneral: "Allgemein",
        .settingsTabBrains: "Gehirne",
        .settingsTabVoice: "Stimme",
        .settingsTabPermissions: "Berechtigungen",
        .settingsTabAbout: "Über",

        .settingsProvider: "Anbieter",
        .settingsBaseURL: "Basis-URL",
        .settingsModel: "Modell",
        .settingsAPIKey: "API-Schlüssel",
        .settingsSaveKey: "Schlüssel speichern",
        .settingsKeySaved: "Im Schlüsselbund gespeichert",
        .settingsNoKey: "Kein Schlüssel gespeichert",
        .settingsSpeakAnswers: "Antworten vorlesen",
        .settingsSpeakAnswersDescription: "Liest Antworten vor, wenn ein Durchlauf endet.",
        .settingsShowNotch: "Aussparung im Leerlauf anzeigen",
        .settingsStartAtLogin: "Bei der Anmeldung öffnen",
        .settingsLanguage: "Sprache",
        .settingsInterfaceLanguage: "Oberflächensprache",
        .settingsToolActivity: "Werkzeugaktivität",
        .settingsRecordToolActivity: "Aktivität aufzeichnen",
        .settingsToolActivityRetention: "Speichert IDs, Dauer und Ergebniscodes bis zum Ausschalten oder Beenden der App.",
        .settingsReplyLanguage: "Antwortsprache",
        .settingsLoginEnabled: "Mac wird bei der Anmeldung geöffnet.",
        .settingsLoginNeedsApproval: "Erlaube Mac unter Systemeinstellungen › Allgemein › Anmeldeobjekte.",
        .settingsLoginDisabled: "Mac wird bei der Anmeldung nicht geöffnet.",
        .settingsLoginUnavailable: "Das Anmeldeobjekt ist in diesem Build nicht verfügbar.",
        .settingsLoginUpdateFailed: "Das Anmeldeobjekt konnte nicht aktualisiert werden. Du kannst es unter Systemeinstellungen › Allgemein › Anmeldeobjekte ändern.",
        .settingsShortcut: "Kurzbefehl",
        .settingsSessionShortcut: "Sitzung starten oder stoppen",
        .settingsSessionShortcutKeys: "⌃⌥Leertaste",

        .permissionGranted: "Erteilt",
        .permissionNotGranted: "Nicht erteilt",
        .permissionDenied: "Abgelehnt",
        .permissionNotDetermined: "Nicht bestimmt",

        .permissionAccessibility: "Bedienungshilfen",
        .permissionScreenRecording: "Bildschirmaufnahme",
        .permissionMicrophone: "Mikrofon",
        .permissionSpeechRecognition: "Spracherkennung",

        .permissionAccessibilitySummary: "Ermöglicht Mac, den Bildschirm zu lesen und Apps für Sie zu bedienen.",
        .permissionScreenRecordingSummary: "Ermöglicht Mac zu sehen, was auf dem Bildschirm ist, wenn Text nicht ausreicht.",
        .permissionMicrophoneSummary: "Ermöglicht Mac zu hören, was Sie sagen.",
        .permissionSpeechRecognitionSummary: "Wandelt Ihre Sprache in Text um.",

        .aboutDescription: "Mac lebt in Ihrer Aussparung und bedient Ihren Computer für Sie – ruhig und nativ.",
        .aboutPrivacy: "Schlüssel bleiben im Schlüsselbund und gehen nur an den von Ihnen gewählten Anbieter. Bildschirminhalt, Sprache und Antworten werden nie protokolliert.",
        .aboutVersion: "Version %@",
        .aboutPrivacyTitle: "Datenschutz",

        .onboardingWelcomeTitle: "Willkommen bei Mac",
        .onboardingWelcomeBody: "Mac lebt in Ihrer Aussparung und bedient Ihren Computer für Sie. Drücken Sie ⌃⌥ und sagen Sie, was Sie brauchen.",
        .onboardingPermissionsTitle: "Berechtigungen",
        .onboardingPermissionsBody: "Mac benötigt einige Systemberechtigungen, um den Bildschirm zu sehen und Sie zu hören. Sie können diese später in den Systemeinstellungen ändern.",
        .onboardingBrainTitle: "Gehirn wählen",
        .onboardingBrainBody: "Wählen Sie einen Anbieter, fügen Sie einen API-Schlüssel ein und wählen Sie ein Modell. Der Schlüssel wird nur in Ihrem Schlüsselbund gespeichert.",
        .onboardingReadyTitle: "Alles bereit",
        .onboardingReadyBody: "Mac ist bereit. Drücken Sie ⌃⌥ oder klicken Sie auf das Symbol in der Menüleiste, um zu beginnen.",
        .onboardingStart: "Mac verwenden",

        .voiceListening: "Hört zu…",
        .voiceSayHeyMac: "Sagen Sie „Hey Mac“",
        .voiceUnavailable: "Sprache nicht verfügbar",
        .voiceMicrophoneNeeded: "Mikrofonberechtigung erforderlich",
        .voiceSpeechRecognitionNeeded: "Berechtigung für Spracherkennung erforderlich",

        .noticeCopied: "Kopiert",
        .noticeDone: "Fertig",
        .noticeSomethingWentWrong: "Etwas ist schiefgelaufen",
    ]

    nonisolated static let japanese: [L10nKey: String] = [
        .appName: "Mac",
        .appTagline: "あなたの Mac を代わりに使ってくれる、静かなアシスタント。",

        .phaseIdle: "待機中",
        .phaseListening: "聞き取り中",
        .phaseThinking: "考え中",
        .phaseActing: "実行中",
        .phaseSpeaking: "読み上げ中",
        .phaseDone: "完了",
        .phaseFailed: "失敗",

        .actionStop: "停止",
        .actionAllow: "許可",
        .actionDeny: "拒否",
        .actionOpenSettings: "設定を開く",
        .actionNext: "次へ",
        .actionBack: "戻る",
        .actionFinish: "完了",
        .actionRefresh: "更新",
        .actionClose: "閉じる",
        .actionCancel: "キャンセル",
        .actionSave: "保存",
        .actionCopy: "コピー",
        .actionOK: "OK",

        .stepReadingScreen: "画面を読み取り中",
        .stepOpeningApp: "アプリを開いています",
        .stepTyping: "入力中",
        .stepClicking: "クリック中",
        .stepScrolling: "スクロール中",
        .stepWaiting: "待機中",
        .stepTakingScreenshot: "スクリーンショットを撮影中",
        .stepMovingPointer: "ポインタを移動中",
        .stepPressingKeys: "キーを押しています",
        .stepProgress: "ステップ %d",

        .errorMissingAPIKey: "API キーがありません",
        .errorAddAPIKey: "設定 › ブレインで API キーを追加してください",
        .errorProvider: "プロバイダエラー",
        .errorTimeout: "リクエストがタイムアウトしました",
        .errorUnreachable: "プロバイダに接続できませんでした",
        .errorMaxSteps: "モデルが同じ処理を繰り返しすぎました",
        .errorCancelled: "キャンセル済み",
        .errorTurnFailed: "ターンに失敗しました",

        .menuStartSession: "セッションを開始",
        .menuStopSession: "セッションを停止",
        .menuTypeToMac: "Mac に入力…",
        .menuSettings: "設定…",
        .menuWelcome: "ようこそ…",
        .menuCheckForUpdates: "アップデートを確認…",
        .menuQuit: "Mac を終了",

        .settingsTabGeneral: "一般",
        .settingsTabBrains: "ブレイン",
        .settingsTabVoice: "音声",
        .settingsTabPermissions: "権限",
        .settingsTabAbout: "Mac について",

        .settingsProvider: "プロバイダ",
        .settingsBaseURL: "ベース URL",
        .settingsModel: "モデル",
        .settingsAPIKey: "API キー",
        .settingsSaveKey: "キーを保存",
        .settingsKeySaved: "キーチェーンに保存済み",
        .settingsNoKey: "キーは保存されていません",
        .settingsSpeakAnswers: "回答を読み上げる",
        .settingsSpeakAnswersDescription: "ターンの終了時に回答を読み上げます。",
        .settingsShowNotch: "待機中もノッチを表示",
        .settingsStartAtLogin: "ログイン時に開く",
        .settingsLanguage: "言語",
        .settingsInterfaceLanguage: "インターフェイスの言語",
        .settingsToolActivity: "ツールのアクティビティ",
        .settingsRecordToolActivity: "アクティビティを記録",
        .settingsToolActivityRetention: "オフにするかアプリを終了するまで、ID、処理時間、結果コードを保持します。",
        .settingsReplyLanguage: "返信の言語",
        .settingsLoginEnabled: "ログイン時にMacが開きます。",
        .settingsLoginNeedsApproval: "「システム設定」›「一般」›「ログイン項目」でMacを許可してください。",
        .settingsLoginDisabled: "ログイン時にMacは開きません。",
        .settingsLoginUnavailable: "このビルドではログイン項目を使用できません。",
        .settingsLoginUpdateFailed: "ログイン項目を更新できませんでした。「システム設定」›「一般」›「ログイン項目」で変更できます。",
        .settingsShortcut: "ショートカット",
        .settingsSessionShortcut: "セッションを開始または停止",
        .settingsSessionShortcutKeys: "⌃⌥スペース",

        .permissionGranted: "許可済み",
        .permissionNotGranted: "未許可",
        .permissionDenied: "拒否済み",
        .permissionNotDetermined: "未設定",

        .permissionAccessibility: "アクセシビリティ",
        .permissionScreenRecording: "画面収録",
        .permissionMicrophone: "マイク",
        .permissionSpeechRecognition: "音声認識",

        .permissionAccessibilitySummary: "Mac が画面を読み取り、アプリを操作できるようにします。",
        .permissionScreenRecordingSummary: "テキストだけでは足りないとき、Mac が画面の内容を見られるようにします。",
        .permissionMicrophoneSummary: "Mac があなたの声を聞けるようにします。",
        .permissionSpeechRecognitionSummary: "話した内容をテキストに変換します。",

        .aboutDescription: "Mac はノッチに住み、静かに、ネイティブに、あなたのコンピュータを代わりに使います。",
        .aboutPrivacy: "キーはキーチェーンに保存され、選んだプロバイダにだけ送られます。画面の内容、音声、回答が記録されることはありません。",
        .aboutVersion: "バージョン %@",
        .aboutPrivacyTitle: "プライバシー",

        .onboardingWelcomeTitle: "Mac へようこそ",
        .onboardingWelcomeBody: "Mac はノッチに住み、あなたのコンピュータを代わりに使います。⌃⌥ を押して、必要なことを話しかけてください。",
        .onboardingPermissionsTitle: "権限",
        .onboardingPermissionsBody: "画面を見てあなたの声を聞くために、Mac にはいくつかのシステム権限が必要です。これらは後でシステム設定から変更できます。",
        .onboardingBrainTitle: "ブレインを選ぶ",
        .onboardingBrainBody: "プロバイダを選び、API キーを貼り付けて、モデルを選択してください。キーはあなたのキーチェーンにのみ保存されます。",
        .onboardingReadyTitle: "準備完了",
        .onboardingReadyBody: "Mac の準備ができました。⌃⌥ を押すか、メニューバーのアイコンをクリックして始めてください。",
        .onboardingStart: "Mac を使い始める",

        .voiceListening: "聞き取り中…",
        .voiceSayHeyMac: "「Hey Mac」と言ってください",
        .voiceUnavailable: "音声を利用できません",
        .voiceMicrophoneNeeded: "マイクの権限が必要です",
        .voiceSpeechRecognitionNeeded: "音声認識の権限が必要です",

        .noticeCopied: "コピーしました",
        .noticeDone: "完了",
        .noticeSomethingWentWrong: "問題が発生しました",
    ]

    nonisolated static let chineseSimplified: [L10nKey: String] = [
        .appName: "Mac",
        .appTagline: "安静地替你操作 Mac 的助手。",

        .phaseIdle: "空闲",
        .phaseListening: "正在聆听",
        .phaseThinking: "正在思考",
        .phaseActing: "正在操作",
        .phaseSpeaking: "正在朗读",
        .phaseDone: "完成",
        .phaseFailed: "失败",

        .actionStop: "停止",
        .actionAllow: "允许",
        .actionDeny: "拒绝",
        .actionOpenSettings: "打开设置",
        .actionNext: "下一步",
        .actionBack: "上一步",
        .actionFinish: "完成",
        .actionRefresh: "刷新",
        .actionClose: "关闭",
        .actionCancel: "取消",
        .actionSave: "保存",
        .actionCopy: "拷贝",
        .actionOK: "好",

        .stepReadingScreen: "正在读取屏幕",
        .stepOpeningApp: "正在打开应用",
        .stepTyping: "正在输入",
        .stepClicking: "正在点按",
        .stepScrolling: "正在滚动",
        .stepWaiting: "正在等待",
        .stepTakingScreenshot: "正在截屏",
        .stepMovingPointer: "正在移动指针",
        .stepPressingKeys: "正在按键",
        .stepProgress: "第 %d 步",

        .errorMissingAPIKey: "缺少 API 密钥",
        .errorAddAPIKey: "请在“设置” › “大脑”中添加 API 密钥",
        .errorProvider: "提供商出错",
        .errorTimeout: "请求超时",
        .errorUnreachable: "无法连接到提供商",
        .errorMaxSteps: "模型循环了太多步",
        .errorCancelled: "已取消",
        .errorTurnFailed: "本轮失败",

        .menuStartSession: "开始会话",
        .menuStopSession: "停止会话",
        .menuTypeToMac: "向 Mac 输入…",
        .menuSettings: "设置…",
        .menuWelcome: "欢迎…",
        .menuCheckForUpdates: "检查更新…",
        .menuQuit: "退出 Mac",

        .settingsTabGeneral: "通用",
        .settingsTabBrains: "大脑",
        .settingsTabVoice: "语音",
        .settingsTabPermissions: "权限",
        .settingsTabAbout: "关于",

        .settingsProvider: "提供商",
        .settingsBaseURL: "基础 URL",
        .settingsModel: "模型",
        .settingsAPIKey: "API 密钥",
        .settingsSaveKey: "保存密钥",
        .settingsKeySaved: "已存于钥匙串",
        .settingsNoKey: "未保存密钥",
        .settingsSpeakAnswers: "朗读回答",
        .settingsSpeakAnswersDescription: "每轮结束时朗读回答。",
        .settingsShowNotch: "空闲时显示刘海",
        .settingsStartAtLogin: "登录时启动",
        .settingsLanguage: "语言",
        .settingsInterfaceLanguage: "界面语言",
        .settingsToolActivity: "工具活动",
        .settingsRecordToolActivity: "记录工具活动",
        .settingsToolActivityRetention: "保留 ID、耗时和结果代码，直到关闭此选项或退出应用。",
        .settingsReplyLanguage: "回复语言",
        .settingsLoginEnabled: "Mac 会在登录时打开。",
        .settingsLoginNeedsApproval: "请在“系统设置”›“通用”›“登录项”中允许 Mac。",
        .settingsLoginDisabled: "Mac 不会在登录时打开。",
        .settingsLoginUnavailable: "此构建版本不支持登录项。",
        .settingsLoginUpdateFailed: "无法更新登录项。你可以在“系统设置”›“通用”›“登录项”中更改。",
        .settingsShortcut: "快捷键",
        .settingsSessionShortcut: "开始或停止会话",
        .settingsSessionShortcutKeys: "⌃⌥空格",

        .permissionGranted: "已授权",
        .permissionNotGranted: "未授权",
        .permissionDenied: "已拒绝",
        .permissionNotDetermined: "未确定",

        .permissionAccessibility: "辅助功能",
        .permissionScreenRecording: "屏幕录制",
        .permissionMicrophone: "麦克风",
        .permissionSpeechRecognition: "语音识别",

        .permissionAccessibilitySummary: "让 Mac 读取屏幕并替你操作应用。",
        .permissionScreenRecordingSummary: "当仅靠文字不够时，让 Mac 看到屏幕内容。",
        .permissionMicrophoneSummary: "让 Mac 听到你说的话。",
        .permissionSpeechRecognitionSummary: "把你的语音转换成文字。",

        .aboutDescription: "Mac 住在你的刘海里，安静而原生地替你操作电脑。",
        .aboutPrivacy: "密钥只保存在钥匙串中，并只发送给你选择的提供商。屏幕内容、语音和回答绝不会被记录。",
        .aboutVersion: "版本 %@",
        .aboutPrivacyTitle: "隐私",

        .onboardingWelcomeTitle: "欢迎使用 Mac",
        .onboardingWelcomeBody: "Mac 住在你的刘海里，替你操作电脑。按下 ⌃⌥，说出你的需求。",
        .onboardingPermissionsTitle: "权限",
        .onboardingPermissionsBody: "Mac 需要几项系统权限才能看到屏幕并听到你的声音。之后你可以在“系统设置”中更改这些权限。",
        .onboardingBrainTitle: "选择大脑",
        .onboardingBrainBody: "选择提供商、粘贴 API 密钥并选择模型。密钥只保存在你的钥匙串中。",
        .onboardingReadyTitle: "一切就绪",
        .onboardingReadyBody: "Mac 已就绪。按下 ⌃⌥ 或点按菜单栏图标即可开始。",
        .onboardingStart: "开始使用 Mac",

        .voiceListening: "正在聆听…",
        .voiceSayHeyMac: "说“Hey Mac”",
        .voiceUnavailable: "语音不可用",
        .voiceMicrophoneNeeded: "需要麦克风权限",
        .voiceSpeechRecognitionNeeded: "需要语音识别权限",

        .noticeCopied: "已拷贝",
        .noticeDone: "完成",
        .noticeSomethingWentWrong: "出了点问题",
    ]

    nonisolated static let portugueseBrazil: [L10nKey: String] = [
        .appName: "Mac",
        .appTagline: "Um assistente discreto que usa o seu Mac por você.",

        .phaseIdle: "Inativo",
        .phaseListening: "Ouvindo",
        .phaseThinking: "Pensando",
        .phaseActing: "Agindo",
        .phaseSpeaking: "Falando",
        .phaseDone: "Concluído",
        .phaseFailed: "Falhou",

        .actionStop: "Parar",
        .actionAllow: "Permitir",
        .actionDeny: "Negar",
        .actionOpenSettings: "Abrir Ajustes",
        .actionNext: "Avançar",
        .actionBack: "Voltar",
        .actionFinish: "Concluir",
        .actionRefresh: "Atualizar",
        .actionClose: "Fechar",
        .actionCancel: "Cancelar",
        .actionSave: "Salvar",
        .actionCopy: "Copiar",
        .actionOK: "OK",

        .stepReadingScreen: "Lendo a tela",
        .stepOpeningApp: "Abrindo um app",
        .stepTyping: "Digitando",
        .stepClicking: "Clicando",
        .stepScrolling: "Rolando a tela",
        .stepWaiting: "Aguardando",
        .stepTakingScreenshot: "Capturando a tela",
        .stepMovingPointer: "Movendo o ponteiro",
        .stepPressingKeys: "Pressionando teclas",
        .stepProgress: "Etapa %d",

        .errorMissingAPIKey: "Chave de API ausente",
        .errorAddAPIKey: "Adicione uma chave de API em Ajustes › Cérebros",
        .errorProvider: "Erro do provedor",
        .errorTimeout: "Tempo limite da solicitação esgotado",
        .errorUnreachable: "Não foi possível conectar ao provedor",
        .errorMaxSteps: "O modelo repetiu o ciclo vezes demais",
        .errorCancelled: "Cancelado",
        .errorTurnFailed: "O turno falhou",

        .menuStartSession: "Iniciar sessão",
        .menuStopSession: "Parar sessão",
        .menuTypeToMac: "Digitar para o Mac…",
        .menuSettings: "Ajustes…",
        .menuWelcome: "Boas-vindas…",
        .menuCheckForUpdates: "Verificar Atualizações…",
        .menuQuit: "Encerrar Mac",

        .settingsTabGeneral: "Geral",
        .settingsTabBrains: "Cérebros",
        .settingsTabVoice: "Voz",
        .settingsTabPermissions: "Permissões",
        .settingsTabAbout: "Sobre",

        .settingsProvider: "Provedor",
        .settingsBaseURL: "URL base",
        .settingsModel: "Modelo",
        .settingsAPIKey: "Chave de API",
        .settingsSaveKey: "Salvar chave",
        .settingsKeySaved: "Salva no Keychain",
        .settingsNoKey: "Nenhuma chave salva",
        .settingsSpeakAnswers: "Ler respostas em voz alta",
        .settingsSpeakAnswersDescription: "Lê as respostas em voz alta quando um turno termina.",
        .settingsShowNotch: "Mostrar o entalhe quando inativo",
        .settingsStartAtLogin: "Abrir ao fazer login",
        .settingsLanguage: "Idioma",
        .settingsInterfaceLanguage: "Idioma da interface",
        .settingsToolActivity: "Atividade das ferramentas",
        .settingsRecordToolActivity: "Registrar a atividade",
        .settingsToolActivityRetention: "Mantém IDs, durações e códigos de resultado até você desativar a opção ou fechar o app.",
        .settingsReplyLanguage: "Idioma das respostas",
        .settingsLoginEnabled: "O Mac abre ao iniciar a sessão.",
        .settingsLoginNeedsApproval: "Permita o Mac em Ajustes do Sistema › Geral › Itens de Início.",
        .settingsLoginDisabled: "O Mac não abre ao iniciar a sessão.",
        .settingsLoginUnavailable: "O item de início está indisponível nesta compilação.",
        .settingsLoginUpdateFailed: "Não foi possível atualizar o item de início. Você pode alterá-lo em Ajustes do Sistema › Geral › Itens de Início.",
        .settingsShortcut: "Atalho",
        .settingsSessionShortcut: "Iniciar ou encerrar uma sessão",
        .settingsSessionShortcutKeys: "⌃⌥Espaço",

        .permissionGranted: "Concedida",
        .permissionNotGranted: "Não concedida",
        .permissionDenied: "Negada",
        .permissionNotDetermined: "Não determinada",

        .permissionAccessibility: "Acessibilidade",
        .permissionScreenRecording: "Gravação de Tela",
        .permissionMicrophone: "Microfone",
        .permissionSpeechRecognition: "Reconhecimento de Fala",

        .permissionAccessibilitySummary: "Permite que o Mac leia a tela e controle apps por você.",
        .permissionScreenRecordingSummary: "Permite que o Mac veja o que está na tela quando só o texto não basta.",
        .permissionMicrophoneSummary: "Permite que o Mac ouça o que você diz.",
        .permissionSpeechRecognitionSummary: "Transforma sua fala em texto.",

        .aboutDescription: "O Mac vive no seu entalhe e usa o seu computador por você, com discrição e de forma nativa.",
        .aboutPrivacy: "As chaves ficam no Keychain e vão apenas para o provedor que você escolher. Conteúdo da tela, fala e respostas nunca são registrados.",
        .aboutVersion: "Versão %@",
        .aboutPrivacyTitle: "Privacidade",

        .onboardingWelcomeTitle: "Boas-vindas ao Mac",
        .onboardingWelcomeBody: "O Mac vive no seu entalhe e usa o seu computador por você. Pressione ⌃⌥ e diga o que precisa.",
        .onboardingPermissionsTitle: "Permissões",
        .onboardingPermissionsBody: "O Mac precisa de algumas permissões do sistema para ver a tela e ouvir você. Você pode alterá-las depois em Ajustes do Sistema.",
        .onboardingBrainTitle: "Escolha um cérebro",
        .onboardingBrainBody: "Escolha um provedor, cole uma chave de API e selecione um modelo. A chave fica salva apenas no seu Keychain.",
        .onboardingReadyTitle: "Tudo pronto",
        .onboardingReadyBody: "O Mac está pronto. Pressione ⌃⌥ ou clique no ícone da barra de menus para começar.",
        .onboardingStart: "Começar a usar o Mac",

        .voiceListening: "Ouvindo…",
        .voiceSayHeyMac: "Diga “Hey Mac”",
        .voiceUnavailable: "Voz indisponível",
        .voiceMicrophoneNeeded: "Permissão de microfone necessária",
        .voiceSpeechRecognitionNeeded: "Permissão de reconhecimento de fala necessária",

        .noticeCopied: "Copiado",
        .noticeDone: "Concluído",
        .noticeSomethingWentWrong: "Algo deu errado",
    ]
}
