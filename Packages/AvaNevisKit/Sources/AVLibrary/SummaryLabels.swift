import AVCore
import Foundation

/// The fixed words of a shared summary, in the language of the summary.
///
/// Taken word for word from the desktop app (`backend/summaries/language_label_data.py` at `4a0e2233`),
/// so that both apps call the same thing the same. A change there has to be made here too.
struct SummaryLabels {
    let title, model, generated, tag, format: String
    /// Under a part for which nothing was found.
    let empty: String
    let timestamp, timestamps: String
    private let facts, tags, sections: [String: String]

    var owner: String { fact(.owner) }
    var due: String { fact(.due) }

    /// `language` is a code such as "de". Without words of its own a language gets the English ones.
    init(language: String, prose: String) {
        var key = TranscriptMarkdown.primaryLanguage(language) ?? "en"
        // Two languages are written in two scripts: the text decides, as on the desktop.
        if key == "zh", prose.contains(where: Self.traditional.contains) { key = "zh-Hant" }
        if key == "pa", prose.unicodeScalars.contains(where: { (0x600 ... 0x6FF).contains($0.value) }) { key = "pa-Arab" }
        let groups = (Self.table[key] ?? Self.table["en"] ?? []).map { $0.components(separatedBy: " | ") }
        func group(_ index: Int, _ keys: [String]) -> [String: String] {
            guard groups.indices.contains(index) else { return [:] }
            return Dictionary(zip(keys, groups[index])) { first, _ in first }
        }
        let page = group(0, Self.pageKeys), fields = group(1, Self.fieldKeys)
        func word(_ words: [String: String], _ key: String) -> String { words[key] ?? "" }
        title = word(page, "title"); model = word(page, "model"); generated = word(page, "generated")
        tag = word(page, "tag"); format = word(page, "format"); empty = word(page, "empty")
        timestamp = word(fields, "timestamp"); timestamps = word(fields, "timestamps")
        facts = fields
        tags = group(2, Self.tagKeys)
        sections = group(3, Self.sectionKeys)
    }

    func fact(_ fact: SummaryFormat.Fact) -> String { facts[fact.rawValue] ?? "" }

    /// The words of a tag, and of the format that goes with it.
    func tag(_ slug: String) -> String { tags[slug] ?? slug }

    /// A part this app does not know gets the words of its key.
    func section(_ key: String) -> String {
        if let words = sections[key] { return words }
        let words = key.replacingOccurrences(of: "_", with: " ")
        return words.prefix(1).uppercased() + words.dropFirst()
    }

    private static let traditional = Set("會議們週準備預還設備問題負責試驗擴學習課講重點總結內容資訊觀眾聲樂錄音聽說話記錄這個為與從後發現關於經過進行應該時間開創藝術製作實踐設計")

    static let pageKeys = ["title", "model", "generated", "tag", "format", "empty"]
    static let fieldKeys = ["owner", "due", "timestamp", "timestamps", "speaker", "party", "theme", "kind"]
    static let tagKeys = SummaryFormat.allCases.map(\.rawValue)
    static let sectionKeys = [
        "topics", "decisions", "action_items", "risks", "open_questions",
        "key_findings", "advice_and_guidance", "next_steps", "instructions_or_prep", "questions_to_follow_up",
        "call_details", "outcomes_and_commitments", "unresolved_issues", "background_and_themes", "key_qa",
        "notable_quotes", "signals_and_highlights", "follow_up_questions", "core_concepts", "examples_and_cases",
        "key_takeaways", "study_questions", "chapters_and_segments", "key_insights", "references_mentioned",
        "sections", "demos_or_steps", "key_thoughts", "ideas", "reminders_and_todos",
        "problem_or_goal", "ideas_explored", "standout_concepts", "tradeoffs_and_concerns", "next_experiments",
        "musical_ideas", "lyrics_and_themes", "mix_and_arrangement", "next_takes", "key_points",
        "outcomes_and_takeaways",
    ]

    /// For each language the words of the page, the fields, the tags and the parts, in the order of their keys.
    static let table: [String: [String]] = [
        "ar": [
            "ملخص | النموذج | تاريخ الإنشاء | الوسم | التنسيق | لم يُسجَّل شيء.",
            "المسؤول | الموعد النهائي | الوقت | الأوقات | المتحدث | الطرف | الموضوع | النوع",
            "اجتماع | موعد | مكالمة هاتفية / دعم | مقابلة | محاضرة / دراسة | بودكاست | فيديو | ملاحظة صوتية | عصف ذهني | موسيقى | أخرى",
            "المواضيع | القرارات | المهام | المخاطر | أسئلة مفتوحة | أهم النتائج | نصائح وإرشادات | الخطوات التالية | التحضير والتعليمات | أسئلة للمتابعة | تفاصيل المكالمة | النتائج والالتزامات | مسائل لم تُحل | الخلفية والمواضيع | أهم الأسئلة والأجوبة | اقتباسات بارزة | إشارات ونقاط بارزة | أسئلة متابعة | المفاهيم الأساسية | أمثلة وحالات | أهم الخلاصات | أسئلة للدراسة | الفصول والمقاطع | أهم الأفكار | المراجع المذكورة | الأقسام | عروض وخطوات | الأفكار الرئيسية | أفكار | تذكيرات ومهام | المشكلة أو الهدف | الأفكار المطروحة | أفكار مميزة | المزايا والعيوب والمخاوف | التجارب التالية | أفكار موسيقية | الكلمات والمواضيع | المزج والتوزيع | التسجيلات التالية | النقاط الرئيسية | النتائج والخلاصات",
        ],
        "bg": [
            "Резюме | Модел | Създадено | Етикет | Формат | Няма записани данни.",
            "Отговорник | Срок | Час | Часове | Говорещ | Страна | Тема | Вид",
            "Среща | Уговорен час | Телефонен разговор / Поддръжка | Интервю | Лекция / Учене | Подкаст | Видео | Гласова бележка | Мозъчна атака | Музика | Друго",
            "Теми | Решения | Задачи | Рискове | Отворени въпроси | Основни констатации | Съвети и насоки | Следващи стъпки | Подготовка и указания | Въпроси за проследяване | Подробности за разговора | Резултати и ангажименти | Нерешени въпроси | Контекст и теми | Основни въпроси и отговори | Важни цитати | Сигнали и акценти | Допълнителни въпроси | Основни понятия | Примери и случаи | Основни изводи | Въпроси за учене | Глави и части | Важни наблюдения | Споменати източници | Раздели | Демонстрации и стъпки | Основни мисли | Идеи | Напомняния и задачи | Проблем или цел | Обсъдени идеи | Открояващи се идеи | Компромиси и притеснения | Следващи опити | Музикални идеи | Текстове и теми | Микс и аранжимент | Следващи записи | Основни точки | Резултати и изводи",
        ],
        "cs": [
            "Shrnutí | Model | Vytvořeno | Štítek | Formát | Nic nebylo zaznamenáno.",
            "Odpovědná osoba | Termín | Čas | Časy | Mluvčí | Strana | Téma | Typ",
            "Schůzka | Objednaný termín | Telefonát / Podpora | Rozhovor | Přednáška / Studium | Podcast | Video | Hlasová poznámka | Brainstorming | Hudba | Ostatní",
            "Témata | Rozhodnutí | Úkoly | Rizika | Otevřené otázky | Hlavní zjištění | Rady a doporučení | Další kroky | Příprava a pokyny | Otázky k dořešení | Podrobnosti hovoru | Výsledky a závazky | Nevyřešené záležitosti | Souvislosti a témata | Hlavní otázky a odpovědi | Důležité citáty | Signály a zajímavosti | Doplňující otázky | Základní pojmy | Příklady a případy | Hlavní závěry | Studijní otázky | Kapitoly a části | Důležité postřehy | Zmíněné zdroje | Oddíly | Ukázky a kroky | Hlavní myšlenky | Nápady | Připomínky a úkoly | Problém nebo cíl | Probrané nápady | Nejlepší nápady | Kompromisy a obavy | Další pokusy | Hudební nápady | Texty a témata | Mix a aranžmá | Další nahrávky | Hlavní body | Výsledky a závěry",
        ],
        "da": [
            "Resumé | Model | Oprettet | Mærke | Format | Intet registreret.",
            "Ansvarlig | Frist | Tidspunkt | Tidspunkter | Taler | Part | Tema | Type",
            "Møde | Aftale | Telefonopkald / Support | Interview | Forelæsning / Studie | Podcast | Video | Talenote | Brainstorm | Musik | Andet",
            "Emner | Beslutninger | Opgaver | Risici | Åbne spørgsmål | Vigtigste fund | Råd og vejledning | Næste skridt | Forberedelse og instruktioner | Spørgsmål til opfølgning | Detaljer om opkaldet | Resultater og aftaler | Uløste problemer | Baggrund og temaer | Vigtige spørgsmål og svar | Vigtige citater | Signaler og højdepunkter | Opfølgende spørgsmål | Centrale begreber | Eksempler og cases | Vigtigste konklusioner | Studiespørgsmål | Kapitler og dele | Vigtige indsigter | Nævnte kilder | Afsnit | Demonstrationer og trin | Vigtigste tanker | Ideer | Påmindelser og opgaver | Problem eller mål | Drøftede ideer | Stærkeste ideer | Fordele, ulemper og bekymringer | Næste forsøg | Musikalske ideer | Tekster og temaer | Mix og arrangement | Næste optagelser | Hovedpunkter | Resultater og konklusioner",
        ],
        "de": [
            "Zusammenfassung | Modell | Erstellt | Kategorie | Format | Keine Einträge erfasst.",
            "Verantwortlich | Fällig | Zeitstempel | Zeitstempel | Sprecher | Partei | Thema | Typ",
            "Besprechung | Termin | Anruf / Support | Interview | Vorlesung / Lernen | Podcast | Video | Sprachnotiz | Brainstorming | Musik | Sonstiges",
            "Themen | Entscheidungen | Aufgaben | Risiken | Offene Fragen | Wichtige Ergebnisse | Hinweise und Empfehlungen | Nächste Schritte | Vorbereitung und Anweisungen | Nachfragen | Anrufdetails | Ergebnisse und Zusagen | Offene Probleme | Hintergrund und Themen | Wichtige Fragen und Antworten | Bemerkenswerte Zitate | Signale und Highlights | Anschlussfragen | Kernkonzepte | Beispiele und Fälle | Zentrale Erkenntnisse | Lernfragen | Kapitel und Abschnitte | Zentrale Einsichten | Erwähnte Referenzen | Abschnitte | Demos und Schritte | Zentrale Gedanken | Ideen | Erinnerungen und Aufgaben | Problem oder Ziel | Erkundete Ideen | Herausragende Konzepte | Abwägungen und Bedenken | Nächste Experimente | Musikalische Ideen | Texte und Themen | Mix und Arrangement | Nächste Aufnahmen | Kernpunkte | Ergebnisse und Fazit",
        ],
        "el": [
            "Περίληψη | Μοντέλο | Δημιουργήθηκε | Ετικέτα | Μορφή | Δεν καταγράφηκε τίποτα.",
            "Υπεύθυνος | Προθεσμία | Ώρα | Ώρες | Ομιλητής | Μέρος | Θέμα | Τύπος",
            "Σύσκεψη | Ραντεβού | Τηλεφώνημα / Υποστήριξη | Συνέντευξη | Διάλεξη / Μελέτη | Podcast | Βίντεο | Φωνητική σημείωση | Καταιγισμός ιδεών | Μουσική | Άλλο",
            "Θέματα | Αποφάσεις | Εργασίες | Κίνδυνοι | Ανοιχτές ερωτήσεις | Κύρια ευρήματα | Συμβουλές και οδηγίες | Επόμενα βήματα | Προετοιμασία και οδηγίες | Ερωτήσεις για αργότερα | Στοιχεία κλήσης | Αποτελέσματα και δεσμεύσεις | Άλυτα ζητήματα | Υπόβαθρο και θέματα | Κύριες ερωτήσεις και απαντήσεις | Σημαντικά αποσπάσματα | Ενδείξεις και σημαντικά σημεία | Επιπλέον ερωτήσεις | Βασικές έννοιες | Παραδείγματα και περιπτώσεις | Κύρια συμπεράσματα | Ερωτήσεις μελέτης | Κεφάλαια και μέρη | Σημαντικές παρατηρήσεις | Πηγές που αναφέρθηκαν | Ενότητες | Επιδείξεις και βήματα | Κύριες σκέψεις | Ιδέες | Υπενθυμίσεις και εργασίες | Πρόβλημα ή στόχος | Ιδέες που συζητήθηκαν | Ιδέες που ξεχωρίζουν | Συμβιβασμοί και ανησυχίες | Επόμενες δοκιμές | Μουσικές ιδέες | Στίχοι και θέματα | Μίξη και ενορχήστρωση | Επόμενες ηχογραφήσεις | Κύρια σημεία | Αποτελέσματα και συμπεράσματα",
        ],
        "en": [
            "Summary | Model | Generated | Tag | Format | None captured.",
            "Owner | Due | Timestamp | Timestamps | Speaker | Party | Theme | Type",
            "Meeting | Appointment | Phone / Support Call | Interview | Lecture / Study | Podcast | Video | Voice Note | Brainstorm | Music | Other",
            "Topics | Decisions | Action Items | Risks | Open Questions | Key Findings | Advice & Guidance | Next Steps | Prep & Instructions | Questions to Follow Up | Call Details | Outcomes & Commitments | Unresolved Issues | Background & Themes | Key Q&A | Notable Quotes | Signals & Highlights | Follow-up Questions | Core Concepts | Examples & Cases | Key Takeaways | Study Questions | Chapters & Segments | Key Insights | References Mentioned | Sections | Demos & Steps | Key Thoughts | Ideas | Reminders & To-Dos | Problem or Goal | Ideas Explored | Standout Concepts | Tradeoffs & Concerns | Next Experiments | Musical Ideas | Lyrics & Themes | Mix & Arrangement | Next Takes | Key Points | Outcomes & Takeaways",
        ],
        "es": [
            "Resumen | Modelo | Generado | Etiqueta | Formato | No se registraron elementos.",
            "Responsable | Fecha límite | Marca de tiempo | Marcas de tiempo | Hablante | Parte | Tema | Tipo",
            "Reunión | Cita | Llamada / Soporte | Entrevista | Clase / Estudio | Pódcast | Vídeo | Nota de voz | Lluvia de ideas | Música | Otro",
            "Temas | Decisiones | Tareas | Riesgos | Preguntas abiertas | Hallazgos clave | Consejos y orientación | Próximos pasos | Preparación e instrucciones | Preguntas de seguimiento | Detalles de la llamada | Resultados y compromisos | Asuntos sin resolver | Contexto y temas | Preguntas y respuestas clave | Citas destacadas | Señales y puntos destacados | Preguntas de seguimiento | Conceptos clave | Ejemplos y casos | Ideas clave | Preguntas de estudio | Capítulos y segmentos | Conclusiones clave | Referencias mencionadas | Secciones | Demostraciones y pasos | Ideas principales | Ideas | Recordatorios y pendientes | Problema u objetivo | Ideas exploradas | Conceptos destacados | Compromisos e inquietudes | Próximos experimentos | Ideas musicales | Letras y temas | Mezcla y arreglos | Próximas tomas | Puntos clave | Resultados y conclusiones",
        ],
        "et": [
            "Kokkuvõte | Mudel | Loodud | Silt | Vorming | Midagi ei ole kirja pandud.",
            "Vastutaja | Tähtaeg | Aeg | Ajad | Kõneleja | Osapool | Teema | Liik",
            "Koosolek | Kohtumine | Telefonikõne / Klienditugi | Intervjuu | Loeng / Õppimine | Taskuhääling | Video | Häälmärkus | Ajurünnak | Muusika | Muu",
            "Teemad | Otsused | Ülesanded | Riskid | Lahtised küsimused | Peamised leiud | Nõuanded ja juhised | Järgmised sammud | Ettevalmistus ja juhised | Küsimused edasiseks | Kõne üksikasjad | Tulemused ja lubadused | Lahendamata probleemid | Taust ja teemad | Peamised küsimused ja vastused | Olulised tsitaadid | Märgid ja tähelepanekud | Lisaküsimused | Põhimõisted | Näited ja juhtumid | Peamised järeldused | Õppeküsimused | Peatükid ja osad | Olulised tähelepanekud | Mainitud allikad | Jaotised | Näidised ja sammud | Peamised mõtted | Ideed | Meeldetuletused ja ülesanded | Probleem või eesmärk | Arutatud ideed | Silmapaistvad ideed | Kompromissid ja mured | Järgmised katsed | Muusikalised ideed | Sõnad ja teemad | Miks ja seade | Järgmised salvestused | Põhipunktid | Tulemused ja järeldused",
        ],
        "fa": [
            "خلاصه | مدل | تاریخ ایجاد | برچسب | قالب | موردی ثبت نشده است.",
            "مسئول | مهلت | زمان | زمان‌ها | گوینده | طرف | موضوع | نوع",
            "جلسه | قرار ملاقات | تماس تلفنی / پشتیبانی | مصاحبه | درس / مطالعه | پادکست | ویدیو | یادداشت صوتی | ایده‌پردازی | موسیقی | سایر",
            "موضوع‌ها | تصمیم‌ها | کارها | خطرها | پرسش‌های باز | یافته‌های مهم | توصیه و راهنمایی | گام‌های بعدی | آمادگی و دستورها | پرسش‌هایی برای پیگیری | جزئیات تماس | نتایج و تعهدها | مسائل حل‌نشده | پیشینه و موضوع‌ها | پرسش‌ها و پاسخ‌های مهم | نقل‌قول‌های مهم | نشانه‌ها و نکات برجسته | پرسش‌های بعدی | مفاهیم اصلی | مثال‌ها و نمونه‌ها | مهم‌ترین نکته‌ها | پرسش‌های درسی | فصل‌ها و بخش‌ها | برداشت‌های مهم | منابع ذکرشده | بخش‌ها | نمایش‌ها و مراحل | فکرهای اصلی | ایده‌ها | یادآوری‌ها و کارها | مشکل یا هدف | ایده‌های بررسی‌شده | ایده‌های برجسته | مزایا، معایب و نگرانی‌ها | آزمایش‌های بعدی | ایده‌های موسیقی | متن ترانه و موضوع‌ها | میکس و تنظیم | ضبط‌های بعدی | نکات اصلی | نتایج و جمع‌بندی",
        ],
        "fi": [
            "Yhteenveto | Malli | Luotu | Tunniste | Muoto | Ei kirjattuja kohtia.",
            "Vastuuhenkilö | Määräaika | Aika | Ajat | Puhuja | Osapuoli | Teema | Tyyppi",
            "Kokous | Tapaaminen | Puhelu / Tuki | Haastattelu | Luento / Opiskelu | Podcast | Video | Äänimuistio | Ideointi | Musiikki | Muu",
            "Aiheet | Päätökset | Tehtävät | Riskit | Avoimet kysymykset | Tärkeimmät havainnot | Neuvot ja ohjeet | Seuraavat vaiheet | Valmistelu ja ohjeet | Selvitettävät kysymykset | Puhelun tiedot | Tulokset ja sitoumukset | Ratkaisemattomat asiat | Tausta ja teemat | Tärkeimmät kysymykset ja vastaukset | Tärkeät lainaukset | Merkit ja kohokohdat | Jatkokysymykset | Keskeiset käsitteet | Esimerkit ja tapaukset | Tärkeimmät opit | Opiskelukysymykset | Luvut ja osat | Tärkeät oivallukset | Mainitut lähteet | Osiot | Esittelyt ja vaiheet | Tärkeimmät ajatukset | Ideat | Muistutukset ja tehtävät | Ongelma tai tavoite | Käsitellyt ideat | Parhaat ideat | Kompromissit ja huolet | Seuraavat kokeilut | Musiikilliset ideat | Sanoitukset ja teemat | Miksaus ja sovitus | Seuraavat otot | Pääkohdat | Tulokset ja johtopäätökset",
        ],
        "fil": [
            "Buod | Modelo | Ginawa noong | Tag | Format | Walang naitala.",
            "Responsable | Takdang petsa | Oras | Mga oras | Nagsasalita | Panig | Tema | Uri",
            "Pulong | Appointment | Tawag sa telepono / Suporta | Panayam | Lektura / Pag-aaral | Podcast | Video | Voice note | Brainstorming | Musika | Iba pa",
            "Mga paksa | Mga desisyon | Mga gagawin | Mga panganib | Mga tanong na wala pang sagot | Mahahalagang natuklasan | Payo at gabay | Mga susunod na hakbang | Paghahanda at mga tagubilin | Mga tanong na babalikan | Mga detalye ng tawag | Mga resulta at pangako | Mga hindi pa nalulutas na isyu | Konteksto at mga tema | Mahahalagang tanong at sagot | Mahahalagang sipi | Mga palatandaan at tampok | Mga karagdagang tanong | Mga pangunahing konsepto | Mga halimbawa at kaso | Mahahalagang aral | Mga tanong sa pag-aaral | Mga kabanata at bahagi | Mahahalagang obserbasyon | Mga nabanggit na sanggunian | Mga seksyon | Mga demo at hakbang | Mga pangunahing kaisipan | Mga ideya | Mga paalala at gagawin | Problema o layunin | Mga tinalakay na ideya | Mga namumukod na ideya | Mga kapalit at alalahanin | Mga susunod na eksperimento | Mga ideya sa musika | Mga liriko at tema | Mix at areglo | Mga susunod na recording | Mga pangunahing punto | Mga resulta at aral",
        ],
        "fr": [
            "Résumé | Modèle | Généré | Étiquette | Format | Aucun élément relevé.",
            "Responsable | Échéance | Horodatage | Horodatages | Intervenant | Partie | Thème | Type",
            "Réunion | Rendez-vous | Appel / Assistance | Entretien | Cours / Étude | Podcast | Vidéo | Mémo vocal | Brainstorming | Musique | Autre",
            "Sujets | Décisions | Actions | Risques | Questions ouvertes | Constats clés | Conseils et recommandations | Prochaines étapes | Préparation et instructions | Questions de suivi | Détails de l'appel | Résultats et engagements | Points non résolus | Contexte et thèmes | Questions et réponses clés | Citations marquantes | Signaux et points forts | Questions de suivi | Concepts clés | Exemples et cas | Points essentiels | Questions de révision | Chapitres et segments | Idées clés | Références mentionnées | Sections | Démos et étapes | Pensées clés | Idées | Rappels et tâches | Problème ou objectif | Idées explorées | Concepts marquants | Compromis et réserves | Prochaines expériences | Idées musicales | Paroles et thèmes | Mixage et arrangement | Prochaines prises | Points clés | Résultats et enseignements",
        ],
        "hi": [
            "सारांश | मॉडल | तैयार किया गया | टैग | प्रारूप | कोई जानकारी दर्ज नहीं की गई।",
            "जिम्मेदार | समय सीमा | समय | समय | वक्ता | पक्ष | विषय | प्रकार",
            "मीटिंग | अपॉइंटमेंट | फ़ोन / सहायता कॉल | साक्षात्कार | व्याख्यान / अध्ययन | पॉडकास्ट | वीडियो | वॉइस नोट | विचार-मंथन | संगीत | अन्य",
            "विषय | निर्णय | कार्य | जोखिम | खुले प्रश्न | मुख्य निष्कर्ष | सलाह और मार्गदर्शन | अगले कदम | तैयारी और निर्देश | अनुवर्ती प्रश्न | कॉल विवरण | परिणाम और प्रतिबद्धताएँ | अनसुलझे मुद्दे | पृष्ठभूमि और विषय | प्रमुख प्रश्नोत्तर | प्रमुख उद्धरण | संकेत और मुख्य बिंदु | अनुवर्ती प्रश्न | मुख्य अवधारणाएँ | उदाहरण और मामले | मुख्य निष्कर्ष | अध्ययन प्रश्न | अध्याय और खंड | मुख्य अंतर्दृष्टि | उल्लिखित संदर्भ | खंड | डेमो और चरण | मुख्य विचार | सुझाव | रिमाइंडर और कार्य | समस्या या लक्ष्य | चर्चित विचार | प्रमुख अवधारणाएँ | समझौते और चिंताएँ | अगले प्रयोग | संगीत विचार | बोल और विषय | मिक्स और व्यवस्था | अगले टेक | मुख्य बिंदु | परिणाम और निष्कर्ष",
        ],
        "hr": [
            "Sažetak | Model | Izrađeno | Oznaka | Format | Nema zabilježenih stavki.",
            "Odgovorna osoba | Rok | Vrijeme | Vremena | Govornik | Strana | Tema | Vrsta",
            "Sastanak | Termin | Telefonski poziv / Podrška | Intervju | Predavanje / Učenje | Podcast | Video | Glasovna bilješka | Oluja ideja | Glazba | Ostalo",
            "Teme | Odluke | Zadaci | Rizici | Otvorena pitanja | Glavni nalazi | Savjeti i smjernice | Sljedeći koraci | Priprema i upute | Pitanja za kasnije | Podaci o pozivu | Rezultati i obveze | Neriješena pitanja | Pozadina i teme | Glavna pitanja i odgovori | Važni citati | Signali i istaknuto | Dodatna pitanja | Osnovni pojmovi | Primjeri i slučajevi | Glavni zaključci | Pitanja za učenje | Poglavlja i dijelovi | Važni uvidi | Spomenuti izvori | Odjeljci | Prikazi i koraci | Glavne misli | Ideje | Podsjetnici i zadaci | Problem ili cilj | Razmotrene ideje | Istaknute ideje | Kompromisi i nedoumice | Sljedeći pokusi | Glazbene ideje | Tekstovi i teme | Miks i aranžman | Sljedeća snimanja | Glavne točke | Rezultati i zaključci",
        ],
        "hu": [
            "Összefoglaló | Modell | Létrehozva | Címke | Formátum | Nincs rögzített elem.",
            "Felelős | Határidő | Időpont | Időpontok | Beszélő | Fél | Téma | Típus",
            "Megbeszélés | Időpont | Telefonhívás / Ügyfélszolgálat | Interjú | Előadás / Tanulás | Podcast | Videó | Hangjegyzet | Ötletelés | Zene | Egyéb",
            "Témák | Döntések | Teendők | Kockázatok | Nyitott kérdések | Fő megállapítások | Tanácsok és útmutatás | Következő lépések | Felkészülés és utasítások | Később tisztázandó kérdések | A hívás részletei | Eredmények és vállalások | Megoldatlan ügyek | Háttér és témák | Fő kérdések és válaszok | Fontos idézetek | Jelek és kiemelések | További kérdések | Alapfogalmak | Példák és esetek | Fő tanulságok | Tanulási kérdések | Fejezetek és részek | Fontos felismerések | Említett források | Szakaszok | Bemutatók és lépések | Fő gondolatok | Ötletek | Emlékeztetők és teendők | Probléma vagy cél | Megvizsgált ötletek | Kiemelkedő ötletek | Kompromisszumok és aggályok | Következő kísérletek | Zenei ötletek | Dalszövegek és témák | Keverés és hangszerelés | Következő felvételek | Fő pontok | Eredmények és tanulságok",
        ],
        "id": [
            "Ringkasan | Model | Dibuat | Tag | Format | Tidak ada yang dicatat.",
            "Penanggung jawab | Tenggat | Waktu | Waktu | Pembicara | Pihak | Tema | Jenis",
            "Rapat | Janji temu | Panggilan telepon / Dukungan | Wawancara | Kuliah / Belajar | Podcast | Video | Catatan suara | Curah pendapat | Musik | Lainnya",
            "Topik | Keputusan | Tugas | Risiko | Pertanyaan terbuka | Temuan utama | Saran dan panduan | Langkah berikutnya | Persiapan dan petunjuk | Pertanyaan untuk ditindaklanjuti | Detail panggilan | Hasil dan komitmen | Masalah yang belum selesai | Latar belakang dan tema | Tanya jawab utama | Kutipan penting | Sinyal dan sorotan | Pertanyaan lanjutan | Konsep inti | Contoh dan kasus | Kesimpulan utama | Pertanyaan belajar | Bab dan bagian | Wawasan utama | Referensi yang disebutkan | Bagian | Demo dan langkah | Pemikiran utama | Ide | Pengingat dan tugas | Masalah atau tujuan | Ide yang dibahas | Ide yang menonjol | Pertimbangan dan kekhawatiran | Percobaan berikutnya | Ide musik | Lirik dan tema | Mixing dan aransemen | Rekaman berikutnya | Poin utama | Hasil dan kesimpulan",
        ],
        "it": [
            "Riepilogo | Modello | Generato | Etichetta | Formato | Nessun elemento registrato.",
            "Responsabile | Scadenza | Orario | Orari | Interlocutore | Parte | Tema | Tipo",
            "Riunione | Appuntamento | Chiamata / Assistenza | Intervista | Lezione / Studio | Podcast | Video | Nota vocale | Brainstorming | Musica | Altro",
            "Argomenti | Decisioni | Attività | Rischi | Domande aperte | Risultati principali | Consigli e indicazioni | Prossimi passi | Preparazione e istruzioni | Domande di approfondimento | Dettagli della chiamata | Esiti e impegni | Questioni irrisolte | Contesto e temi | Domande e risposte chiave | Citazioni rilevanti | Segnali e punti salienti | Domande successive | Concetti fondamentali | Esempi e casi | Punti chiave | Domande di studio | Capitoli e segmenti | Spunti principali | Riferimenti citati | Sezioni | Demo e passaggi | Pensieri principali | Idee | Promemoria e attività | Problema o obiettivo | Idee esplorate | Concetti più promettenti | Compromessi e dubbi | Prossimi esperimenti | Idee musicali | Testi e temi | Mix e arrangiamento | Prossime riprese | Punti principali | Esiti e conclusioni",
        ],
        "ja": [
            "要約 | モデル | 生成日時 | タグ | フォーマット | 記録された項目はありません。",
            "担当者 | 期限 | 時刻 | 時刻 | 話者 | 相手 | テーマ | 種別",
            "会議 | 予約・面談 | 電話・サポート通話 | インタビュー・面接 | 講義・学習 | ポッドキャスト | 動画 | ボイスメモ | ブレスト | 音楽 | その他",
            "議題 | 決定事項 | 作業項目 | リスク | 未解決の質問 | 主な所見 | 助言と方針 | 次のステップ | 事前準備と指示 | 確認したい質問 | 通話の詳細 | 結果と約束事項 | 未解決の課題 | 背景とテーマ | 主な質疑応答 | 印象的な発言 | 注目ポイント | 追加の確認事項 | 重要概念 | 具体例とケース | 主な学び | 復習問題 | チャプター・構成 | 重要な示唆 | 言及された資料 | セクション | デモ・手順 | 主な考え | アイデア | リマインダー・やること | 課題・目標 | 検討したアイデア | 有力なコンセプト | トレードオフと懸念 | 次の実験 | 音楽的アイデア | 歌詞・テーマ | ミックス・編曲 | 次のテイク | 要点 | 結果とまとめ",
        ],
        "ko": [
            "요약 | 모델 | 생성 시각 | 태그 | 형식 | 기록된 항목이 없습니다.",
            "담당자 | 기한 | 시각 | 시각 | 화자 | 당사자 | 주제 | 유형",
            "회의 | 예약 / 상담 | 전화 / 지원 통화 | 인터뷰 / 면접 | 강의 / 학습 | 팟캐스트 | 동영상 | 음성 메모 | 브레인스토밍 | 음악 | 기타",
            "주제 | 결정 사항 | 작업 항목 | 위험 | 미해결 질문 | 주요 소견 | 조언 및 안내 | 다음 단계 | 준비 및 안내 사항 | 후속 질문 | 통화 세부 정보 | 결과 및 약속 | 미해결 문제 | 배경 및 주제 | 주요 질의응답 | 주요 인용구 | 핵심 신호 및 하이라이트 | 후속 질문 | 핵심 개념 | 예시 및 사례 | 핵심 요점 | 학습 질문 | 챕터 및 구간 | 핵심 통찰 | 언급된 참고 자료 | 섹션 | 데모 및 단계 | 핵심 생각 | 아이디어 | 리마인더 및 할 일 | 문제 또는 목표 | 탐색한 아이디어 | 주요 콘셉트 | 트레이드오프 및 우려 | 다음 실험 | 음악적 아이디어 | 가사 및 테마 | 믹스 및 편곡 | 다음 테이크 | 핵심 포인트 | 결과 및 요점",
        ],
        "lt": [
            "Santrauka | Modelis | Sukurta | Žyma | Formatas | Nieko neužfiksuota.",
            "Atsakingas asmuo | Terminas | Laikas | Laikai | Kalbėtojas | Šalis | Tema | Tipas",
            "Susitikimas | Vizitas | Telefono skambutis / Pagalba | Interviu | Paskaita / Mokymasis | Tinklalaidė | Vaizdo įrašas | Balso pastaba | Idėjų generavimas | Muzika | Kita",
            "Temos | Sprendimai | Užduotys | Rizikos | Atviri klausimai | Pagrindinės išvados | Patarimai ir gairės | Kiti žingsniai | Pasiruošimas ir nurodymai | Klausimai, prie kurių grįžti | Skambučio informacija | Rezultatai ir įsipareigojimai | Neišspręsti klausimai | Aplinkybės ir temos | Pagrindiniai klausimai ir atsakymai | Svarbios citatos | Ženklai ir svarbiausi momentai | Papildomi klausimai | Pagrindinės sąvokos | Pavyzdžiai ir atvejai | Svarbiausios pamokos | Mokymosi klausimai | Skyriai ir dalys | Svarbios įžvalgos | Paminėti šaltiniai | Dalys | Demonstracijos ir žingsniai | Pagrindinės mintys | Idėjos | Priminimai ir užduotys | Problema arba tikslas | Aptartos idėjos | Išskirtinės idėjos | Kompromisai ir nuogąstavimai | Kiti bandymai | Muzikinės idėjos | Dainų žodžiai ir temos | Miksas ir aranžuotė | Kiti įrašai | Pagrindiniai punktai | Rezultatai ir išvados",
        ],
        "lv": [
            "Kopsavilkums | Modelis | Izveidots | Birka | Formāts | Nekas nav pierakstīts.",
            "Atbildīgais | Termiņš | Laiks | Laiki | Runātājs | Puse | Tēma | Veids",
            "Sapulce | Pieraksts | Tālruņa zvans / Atbalsts | Intervija | Lekcija / Mācības | Podkāsts | Video | Balss piezīme | Ideju vētra | Mūzika | Cits",
            "Tēmas | Lēmumi | Uzdevumi | Riski | Atklātie jautājumi | Galvenie atklājumi | Padomi un norādes | Nākamie soļi | Sagatavošanās un norādījumi | Jautājumi vēlākam laikam | Zvana informācija | Rezultāti un saistības | Neatrisinātie jautājumi | Priekšvēsture un tēmas | Galvenie jautājumi un atbildes | Svarīgi citāti | Signāli un svarīgākais | Papildu jautājumi | Pamatjēdzieni | Piemēri un gadījumi | Galvenie secinājumi | Mācību jautājumi | Nodaļas un daļas | Svarīgas atziņas | Minētie avoti | Sadaļas | Demonstrācijas un soļi | Galvenās domas | Idejas | Atgādinājumi un uzdevumi | Problēma vai mērķis | Apspriestās idejas | Izcilākās idejas | Kompromisi un bažas | Nākamie eksperimenti | Muzikālās idejas | Dziesmu vārdi un tēmas | Miksēšana un aranžējums | Nākamie ieraksti | Galvenie punkti | Rezultāti un secinājumi",
        ],
        "mk": [
            "Резиме | Модел | Создадено | Ознака | Формат | Нема забележани ставки.",
            "Одговорно лице | Рок | Време | Времиња | Говорник | Страна | Тема | Вид",
            "Состанок | Закажан термин | Телефонски повик / Поддршка | Интервју | Предавање / Учење | Подкаст | Видео | Гласовна белешка | Бура на идеи | Музика | Друго",
            "Теми | Одлуки | Задачи | Ризици | Отворени прашања | Главни наоди | Совети и насоки | Следни чекори | Подготовка и упатства | Прашања за подоцна | Детали за повикот | Резултати и обврски | Нерешени прашања | Позадина и теми | Главни прашања и одговори | Важни цитати | Сигнали и истакнато | Дополнителни прашања | Основни поими | Примери и случаи | Главни заклучоци | Прашања за учење | Поглавја и делови | Важни согледувања | Споменати извори | Делови | Прикази и чекори | Главни мисли | Идеи | Потсетници и задачи | Проблем или цел | Разгледани идеи | Истакнати идеи | Компромиси и грижи | Следни обиди | Музички идеи | Текстови и теми | Микс и аранжман | Следни снимања | Главни точки | Резултати и заклучоци",
        ],
        "ms": [
            "Ringkasan | Model | Dibuat | Tag | Format | Tiada apa-apa dicatat.",
            "Penanggungjawab | Tarikh akhir | Masa | Masa | Penutur | Pihak | Tema | Jenis",
            "Mesyuarat | Janji temu | Panggilan telefon / Sokongan | Temu bual | Kuliah / Pembelajaran | Podcast | Video | Nota suara | Sumbang saran | Muzik | Lain-lain",
            "Topik | Keputusan | Tugasan | Risiko | Soalan terbuka | Penemuan utama | Nasihat dan panduan | Langkah seterusnya | Persediaan dan arahan | Soalan untuk susulan | Butiran panggilan | Hasil dan komitmen | Isu yang belum selesai | Latar belakang dan tema | Soal jawab utama | Petikan penting | Petunjuk dan sorotan | Soalan susulan | Konsep asas | Contoh dan kes | Pengajaran utama | Soalan pembelajaran | Bab dan bahagian | Pandangan penting | Rujukan yang disebut | Bahagian | Demo dan langkah | Pemikiran utama | Idea | Peringatan dan tugasan | Masalah atau matlamat | Idea yang dibincangkan | Idea yang menonjol | Pertimbangan dan kebimbangan | Percubaan seterusnya | Idea muzik | Lirik dan tema | Adunan dan gubahan | Rakaman seterusnya | Perkara utama | Hasil dan kesimpulan",
        ],
        "mt": [
            "Sommarju | Mudell | Maħluq | Tikketta | Format | Ma ġie rreġistrat xejn.",
            "Responsabbli | Skadenza | Ħin | Ħinijiet | Kelliem | Parti | Tema | Tip",
            "Laqgħa | Appuntament | Telefonata / Appoġġ | Intervista | Lezzjoni / Studju | Podcast | Vidjo | Nota bil-vuċi | Ġbir ta' ideat | Mużika | Oħrajn",
            "Suġġetti | Deċiżjonijiet | Kompiti | Riskji | Mistoqsijiet miftuħa | Sejbiet ewlenin | Pariri u gwida | Passi li jmiss | Tħejjija u struzzjonijiet | Mistoqsijiet għal aktar tard | Dettalji tat-telefonata | Riżultati u impenji | Kwistjonijiet mhux solvuti | Sfond u temi | Mistoqsijiet u risposti ewlenin | Kwotazzjonijiet importanti | Sinjali u punti importanti | Mistoqsijiet oħra | Kunċetti bażiċi | Eżempji u każijiet | Lezzjonijiet ewlenin | Mistoqsijiet għall-istudju | Kapitli u partijiet | Osservazzjonijiet importanti | Referenzi msemmija | Taqsimiet | Dimostrazzjonijiet u passi | Ħsibijiet ewlenin | Ideat | Tfakkiriet u kompiti | Problema jew għan | Ideat diskussi | Ideat li jispikkaw | Kompromessi u tħassib | Esperimenti li jmiss | Ideat mużikali | Lirika u temi | Taħlit u arranġament | Reġistrazzjonijiet li jmiss | Punti ewlenin | Riżultati u konklużjonijiet",
        ],
        "nl": [
            "Samenvatting | Model | Gemaakt | Label | Indeling | Niets vastgelegd.",
            "Verantwoordelijke | Deadline | Tijdstip | Tijdstippen | Spreker | Partij | Thema | Type",
            "Vergadering | Afspraak | Telefoongesprek / Support | Interview | College / Studie | Podcast | Video | Spraaknotitie | Brainstorm | Muziek | Overig",
            "Onderwerpen | Besluiten | Actiepunten | Risico's | Open vragen | Belangrijkste bevindingen | Advies en begeleiding | Volgende stappen | Voorbereiding en instructies | Vragen om op te volgen | Details van het gesprek | Resultaten en afspraken | Onopgeloste kwesties | Achtergrond en thema's | Belangrijkste vragen en antwoorden | Opvallende citaten | Signalen en hoogtepunten | Vervolgvragen | Kernbegrippen | Voorbeelden en casussen | Belangrijkste lessen | Studievragen | Hoofdstukken en delen | Belangrijke inzichten | Genoemde bronnen | Onderdelen | Demo's en stappen | Belangrijkste gedachten | Ideeën | Herinneringen en taken | Probleem of doel | Besproken ideeën | Opvallende ideeën | Afwegingen en zorgen | Volgende experimenten | Muzikale ideeën | Songteksten en thema's | Mix en arrangement | Volgende opnames | Hoofdpunten | Resultaten en conclusies",
        ],
        "pa": [
            "ਸਾਰ | ਮਾਡਲ | ਤਿਆਰ ਕੀਤਾ | ਟੈਗ | ਫਾਰਮੈਟ | ਕੋਈ ਜਾਣਕਾਰੀ ਦਰਜ ਨਹੀਂ ਕੀਤੀ ਗਈ।",
            "ਜ਼ਿੰਮੇਵਾਰ | ਮਿਆਦ | ਸਮਾਂ | ਸਮੇਂ | ਬੁਲਾਰਾ | ਧਿਰ | ਵਿਸ਼ਾ | ਕਿਸਮ",
            "ਮੀਟਿੰਗ | ਮੁਲਾਕਾਤ | ਫ਼ੋਨ / ਸਹਾਇਤਾ ਕਾਲ | ਇੰਟਰਵਿਊ | ਲੈਕਚਰ / ਅਧਿਐਨ | ਪੌਡਕਾਸਟ | ਵੀਡੀਓ | ਵੌਇਸ ਨੋਟ | ਵਿਚਾਰ-ਮੰਥਨ | ਸੰਗੀਤ | ਹੋਰ",
            "ਵਿਸ਼ੇ | ਫ਼ੈਸਲੇ | ਕੰਮ | ਜੋਖਮ | ਖੁੱਲ੍ਹੇ ਸਵਾਲ | ਮੁੱਖ ਨਤੀਜੇ | ਸਲਾਹ ਅਤੇ ਮਾਰਗਦਰਸ਼ਨ | ਅਗਲੇ ਕਦਮ | ਤਿਆਰੀ ਅਤੇ ਹਦਾਇਤਾਂ | ਅਗਲੇ ਸਵਾਲ | ਕਾਲ ਦੇ ਵੇਰਵੇ | ਨਤੀਜੇ ਅਤੇ ਵਾਅਦੇ | ਅਣਸੁਲਝੇ ਮੁੱਦੇ | ਪਿਛੋਕੜ ਅਤੇ ਵਿਸ਼ੇ | ਮੁੱਖ ਸਵਾਲ-ਜਵਾਬ | ਮਹੱਤਵਪੂਰਨ ਹਵਾਲੇ | ਮੁੱਖ ਸੰਕੇਤ ਅਤੇ ਝਲਕੀਆਂ | ਅਗਲੇ ਸਵਾਲ | ਮੁੱਖ ਸਿਧਾਂਤ | ਉਦਾਹਰਣਾਂ ਅਤੇ ਮਾਮਲੇ | ਮੁੱਖ ਸਿੱਟੇ | ਅਭਿਆਸ ਸਵਾਲ | ਅਧਿਆਇ ਅਤੇ ਹਿੱਸੇ | ਮੁੱਖ ਵਿਚਾਰ | ਜ਼ਿਕਰ ਕੀਤੇ ਹਵਾਲੇ | ਭਾਗ | ਡੈਮੋ ਅਤੇ ਕਦਮ | ਮੁੱਖ ਵਿਚਾਰ | ਵਿਚਾਰ | ਯਾਦ-ਦਹਾਨੀਆਂ ਅਤੇ ਕੰਮ | ਸਮੱਸਿਆ ਜਾਂ ਟੀਚਾ | ਵਿਚਾਰੇ ਗਏ ਸੁਝਾਅ | ਪ੍ਰਮੁੱਖ ਵਿਚਾਰ | ਚੁਣੌਤੀਆਂ ਅਤੇ ਚਿੰਤਾਵਾਂ | ਅਗਲੇ ਤਜਰਬੇ | ਸੰਗੀਤਕ ਵਿਚਾਰ | ਬੋਲ ਅਤੇ ਵਿਸ਼ੇ | ਮਿਕਸ ਅਤੇ ਸੰਗੀਤ ਪ੍ਰਬੰਧ | ਅਗਲੀਆਂ ਰਿਕਾਰਡਿੰਗਾਂ | ਮੁੱਖ ਨੁਕਤੇ | ਨਤੀਜੇ ਅਤੇ ਸਿੱਟੇ",
        ],
        "pa-Arab": [
            "خلاصہ | ماڈل | تیار کیتا | ٹیگ | فارمیٹ | کوئی معلومات درج نہیں کیتیاں گئیاں۔",
            "ذمہ وار | آخری تاریخ | ویلا | ویلے | بولن والا | فریق | موضوع | قسم",
            "میٹنگ | ملاقات | فون / سپورٹ کال | انٹرویو | لیکچر / مطالعہ | پوڈکاسٹ | ویڈیو | وائس نوٹ | غور و فکر | موسیقی | ہور",
            "موضوع | فیصلے | کم | خطرے | کھلے سوال | اہم نتائج | مشورہ تے رہنمائی | اگلے قدم | تیاری تے ہدایات | مزید سوال | کال دی تفصیل | نتائج تے وعدے | حل نہ ہوئے مسئلے | پس منظر تے موضوع | اہم سوال جواب | اہم اقوال | اہم اشارے تے جھلکیاں | مزید سوال | بنیادی تصورات | مثالاں تے معاملے | اہم نکات | مطالعے دے سوال | باب تے حصے | اہم خیالات | ذکر کیتے گئے حوالے | حصے | ڈیمو تے قدم | اہم سوچاں | خیالات | یاد دہانیاں تے کم | مسئلہ یا مقصد | زیر غور خیالات | نمایاں تصورات | سمجھوتے تے خدشات | اگلے تجربے | موسیقی دے خیالات | بول تے موضوعات | مکس تے ترتیب | اگلے ٹیک | اہم نکات | نتائج تے خلاصہ",
        ],
        "pl": [
            "Podsumowanie | Model | Utworzono | Etykieta | Format | Nic nie zapisano.",
            "Osoba odpowiedzialna | Termin | Czas | Czasy | Mówca | Strona | Temat | Rodzaj",
            "Spotkanie | Wizyta | Rozmowa telefoniczna / Wsparcie | Wywiad | Wykład / Nauka | Podcast | Wideo | Notatka głosowa | Burza mózgów | Muzyka | Inne",
            "Tematy | Decyzje | Zadania | Ryzyka | Otwarte pytania | Najważniejsze ustalenia | Rady i wskazówki | Następne kroki | Przygotowanie i instrukcje | Pytania do wyjaśnienia | Szczegóły rozmowy | Wyniki i zobowiązania | Nierozwiązane sprawy | Tło i tematy | Najważniejsze pytania i odpowiedzi | Ważne cytaty | Sygnały i najważniejsze momenty | Dodatkowe pytania | Podstawowe pojęcia | Przykłady i przypadki | Najważniejsze wnioski | Pytania do nauki | Rozdziały i części | Ważne spostrzeżenia | Wspomniane źródła | Sekcje | Pokazy i kroki | Główne myśli | Pomysły | Przypomnienia i zadania | Problem lub cel | Omówione pomysły | Wyróżniające się pomysły | Kompromisy i obawy | Następne próby | Pomysły muzyczne | Teksty i tematy | Miks i aranżacja | Następne nagrania | Główne punkty | Wyniki i wnioski",
        ],
        "pt": [
            "Resumo | Modelo | Gerado | Etiqueta | Formato | Nenhum item registrado.",
            "Responsável | Prazo | Horário | Horários | Participante | Parte | Tema | Tipo",
            "Reunião | Consulta / Compromisso | Chamada / Suporte | Entrevista | Aula / Estudo | Podcast | Vídeo | Nota de voz | Brainstorm | Música | Outro",
            "Temas | Decisões | Tarefas | Riscos | Questões em aberto | Principais achados | Conselhos e orientações | Próximos passos | Preparo e instruções | Perguntas de acompanhamento | Detalhes da chamada | Resultados e compromissos | Pendências não resolvidas | Contexto e temas | Perguntas e respostas principais | Citações marcantes | Sinais e destaques | Perguntas de acompanhamento | Conceitos centrais | Exemplos e casos | Principais lições | Questões de estudo | Capítulos e segmentos | Insights principais | Referências citadas | Seções | Demonstrações e passos | Ideias principais | Ideias | Lembretes e tarefas | Problema ou objetivo | Ideias exploradas | Conceitos em destaque | Compromissos e preocupações | Próximos experimentos | Ideias musicais | Letras e temas | Mixagem e arranjo | Próximas gravações | Pontos principais | Resultados e conclusões",
        ],
        "ro": [
            "Rezumat | Model | Creat | Etichetă | Format | Nu a fost notat nimic.",
            "Responsabil | Termen | Moment | Momente | Vorbitor | Parte | Temă | Tip",
            "Întâlnire | Programare | Apel telefonic / Asistență | Interviu | Curs / Studiu | Podcast | Video | Notă vocală | Brainstorming | Muzică | Altele",
            "Subiecte | Decizii | Sarcini | Riscuri | Întrebări deschise | Constatări principale | Sfaturi și îndrumări | Pașii următori | Pregătire și instrucțiuni | Întrebări de urmărit | Detaliile apelului | Rezultate și angajamente | Probleme nerezolvate | Context și teme | Întrebări și răspunsuri principale | Citate importante | Semnale și momente importante | Întrebări suplimentare | Concepte de bază | Exemple și cazuri | Concluzii principale | Întrebări de studiu | Capitole și părți | Observații importante | Surse menționate | Secțiuni | Demonstrații și pași | Gânduri principale | Idei | Mementouri și sarcini | Problemă sau obiectiv | Idei discutate | Idei remarcabile | Compromisuri și îngrijorări | Experimentele următoare | Idei muzicale | Versuri și teme | Mixaj și aranjament | Înregistrările următoare | Puncte principale | Rezultate și concluzii",
        ],
        "ru": [
            "Краткое содержание | Модель | Создано | Метка | Формат | Ничего не записано.",
            "Ответственный | Срок | Время | Время | Говорящий | Сторона | Тема | Тип",
            "Встреча | Приём | Телефонный звонок / Поддержка | Интервью | Лекция / Учёба | Подкаст | Видео | Голосовая заметка | Мозговой штурм | Музыка | Другое",
            "Темы | Решения | Задачи | Риски | Открытые вопросы | Главные выводы | Советы и рекомендации | Следующие шаги | Подготовка и указания | Вопросы на потом | Подробности звонка | Результаты и обязательства | Нерешённые вопросы | Предыстория и темы | Главные вопросы и ответы | Важные цитаты | Сигналы и важные моменты | Дополнительные вопросы | Основные понятия | Примеры и случаи | Главное | Вопросы для изучения | Главы и части | Важные наблюдения | Упомянутые источники | Разделы | Демонстрации и шаги | Главные мысли | Идеи | Напоминания и задачи | Проблема или цель | Рассмотренные идеи | Яркие идеи | Компромиссы и опасения | Следующие эксперименты | Музыкальные идеи | Тексты и темы | Сведение и аранжировка | Следующие записи | Основные моменты | Результаты и выводы",
        ],
        "sk": [
            "Zhrnutie | Model | Vytvorené | Štítok | Formát | Nič nebolo zaznamenané.",
            "Zodpovedná osoba | Termín | Čas | Časy | Hovoriaci | Strana | Téma | Typ",
            "Stretnutie | Dohodnutý termín | Telefonát / Podpora | Rozhovor | Prednáška / Štúdium | Podcast | Video | Hlasová poznámka | Brainstorming | Hudba | Ostatné",
            "Témy | Rozhodnutia | Úlohy | Riziká | Otvorené otázky | Hlavné zistenia | Rady a odporúčania | Ďalšie kroky | Príprava a pokyny | Otázky na doriešenie | Podrobnosti hovoru | Výsledky a záväzky | Nevyriešené záležitosti | Súvislosti a témy | Hlavné otázky a odpovede | Dôležité citáty | Signály a zaujímavosti | Doplňujúce otázky | Základné pojmy | Príklady a prípady | Hlavné závery | Študijné otázky | Kapitoly a časti | Dôležité postrehy | Spomenuté zdroje | Oddiely | Ukážky a kroky | Hlavné myšlienky | Nápady | Pripomienky a úlohy | Problém alebo cieľ | Prebraté nápady | Najlepšie nápady | Kompromisy a obavy | Ďalšie pokusy | Hudobné nápady | Texty a témy | Mix a aranžmán | Ďalšie nahrávky | Hlavné body | Výsledky a závery",
        ],
        "sl": [
            "Povzetek | Model | Ustvarjeno | Oznaka | Oblika | Nič ni zabeleženo.",
            "Odgovorna oseba | Rok | Čas | Časi | Govorec | Stran | Tema | Vrsta",
            "Sestanek | Termin | Telefonski klic / Podpora | Intervju | Predavanje / Učenje | Podkast | Video | Glasovna beležka | Zbiranje idej | Glasba | Drugo",
            "Teme | Odločitve | Naloge | Tveganja | Odprta vprašanja | Glavne ugotovitve | Nasveti in smernice | Naslednji koraki | Priprava in navodila | Vprašanja za pozneje | Podrobnosti klica | Rezultati in obveznosti | Nerešene zadeve | Ozadje in teme | Glavna vprašanja in odgovori | Pomembni citati | Znaki in poudarki | Dodatna vprašanja | Osnovni pojmi | Zgledi in primeri | Glavni sklepi | Vprašanja za učenje | Poglavja in deli | Pomembna spoznanja | Omenjeni viri | Razdelki | Prikazi in koraki | Glavne misli | Ideje | Opomniki in naloge | Težava ali cilj | Obravnavane ideje | Izstopajoče ideje | Kompromisi in pomisleki | Naslednji poskusi | Glasbene ideje | Besedila in teme | Miks in aranžma | Naslednji posnetki | Glavne točke | Rezultati in sklepi",
        ],
        "sv": [
            "Sammanfattning | Modell | Skapad | Tagg | Format | Inget antecknat.",
            "Ansvarig | Förfaller | Tidpunkt | Tidpunkter | Talare | Part | Tema | Typ",
            "Möte | Bokad tid | Telefonsamtal / Support | Intervju | Föreläsning / Studier | Podd | Video | Röstanteckning | Brainstorming | Musik | Övrigt",
            "Ämnen | Beslut | Uppgifter | Risker | Öppna frågor | Viktigaste resultaten | Råd och vägledning | Nästa steg | Förberedelser och instruktioner | Frågor att följa upp | Uppgifter om samtalet | Resultat och åtaganden | Olösta frågor | Bakgrund och teman | Viktiga frågor och svar | Viktiga citat | Signaler och höjdpunkter | Följdfrågor | Grundläggande begrepp | Exempel och fall | Viktigaste lärdomarna | Studiefrågor | Kapitel och delar | Viktiga insikter | Nämnda källor | Avsnitt | Demonstrationer och steg | Viktigaste tankarna | Idéer | Påminnelser och uppgifter | Problem eller mål | Diskuterade idéer | Idéer som sticker ut | Avvägningar och farhågor | Nästa experiment | Musikaliska idéer | Texter och teman | Mix och arrangemang | Nästa tagningar | Huvudpunkter | Resultat och slutsatser",
        ],
        "th": [
            "สรุป | โมเดล | สร้างเมื่อ | แท็ก | รูปแบบ | ไม่มีข้อมูลที่บันทึกไว้",
            "ผู้รับผิดชอบ | กำหนดเสร็จ | เวลา | เวลา | ผู้พูด | ฝ่าย | ธีม | ประเภท",
            "การประชุม | การนัดหมาย | โทรศัพท์ / ฝ่ายสนับสนุน | การสัมภาษณ์ | การบรรยาย / การเรียน | พอดแคสต์ | วิดีโอ | บันทึกเสียง | ระดมความคิด | ดนตรี | อื่น ๆ",
            "หัวข้อ | การตัดสินใจ | สิ่งที่ต้องทำ | ความเสี่ยง | คำถามที่ยังไม่มีคำตอบ | ข้อค้นพบสำคัญ | คำแนะนำและแนวทาง | ขั้นตอนต่อไป | การเตรียมตัวและคำแนะนำ | คำถามที่ต้องติดตาม | รายละเอียดการโทร | ผลลัพธ์และข้อตกลง | ปัญหาที่ยังไม่ได้แก้ไข | ความเป็นมาและธีม | คำถามและคำตอบสำคัญ | คำพูดสำคัญ | สัญญาณและจุดเด่น | คำถามเพิ่มเติม | แนวคิดหลัก | ตัวอย่างและกรณี | สิ่งสำคัญที่ได้เรียนรู้ | คำถามสำหรับทบทวน | บทและช่วง | ข้อสังเกตสำคัญ | แหล่งอ้างอิงที่กล่าวถึง | ส่วนต่าง ๆ | การสาธิตและขั้นตอน | ความคิดหลัก | ไอเดีย | การเตือนและสิ่งที่ต้องทำ | ปัญหาหรือเป้าหมาย | ไอเดียที่พูดคุยกัน | ไอเดียที่โดดเด่น | ข้อดีข้อเสียและข้อกังวล | การทดลองต่อไป | ไอเดียดนตรี | เนื้อเพลงและธีม | การมิกซ์และการเรียบเรียง | การบันทึกครั้งต่อไป | ประเด็นหลัก | ผลลัพธ์และข้อสรุป",
        ],
        "tr": [
            "Özet | Model | Oluşturuldu | Etiket | Biçim | Kaydedilen bir şey yok.",
            "Sorumlu | Son tarih | Zaman | Zamanlar | Konuşmacı | Taraf | Tema | Tür",
            "Toplantı | Randevu | Telefon / Destek görüşmesi | Röportaj | Ders / Çalışma | Podcast | Video | Sesli not | Beyin fırtınası | Müzik | Diğer",
            "Konular | Kararlar | Yapılacaklar | Riskler | Açık sorular | Önemli bulgular | Öneriler ve yönlendirme | Sonraki adımlar | Hazırlık ve talimatlar | Takip edilecek sorular | Görüşme ayrıntıları | Sonuçlar ve taahhütler | Çözülmemiş konular | Arka plan ve temalar | Önemli sorular ve yanıtlar | Önemli alıntılar | İşaretler ve öne çıkanlar | Ek sorular | Temel kavramlar | Örnekler ve vakalar | Önemli çıkarımlar | Çalışma soruları | Bölümler ve kısımlar | Önemli görüşler | Sözü edilen kaynaklar | Bölümler | Gösterimler ve adımlar | Ana düşünceler | Fikirler | Hatırlatmalar ve yapılacaklar | Sorun veya hedef | Ele alınan fikirler | Öne çıkan fikirler | Ödünler ve endişeler | Sonraki denemeler | Müzik fikirleri | Sözler ve temalar | Miks ve düzenleme | Sonraki kayıtlar | Ana noktalar | Sonuçlar ve çıkarımlar",
        ],
        "uk": [
            "Підсумок | Модель | Створено | Мітка | Формат | Нічого не записано.",
            "Відповідальна особа | Термін | Час | Час | Мовець | Сторона | Тема | Тип",
            "Зустріч | Прийом | Телефонний дзвінок / Підтримка | Інтерв'ю | Лекція / Навчання | Подкаст | Відео | Голосова нотатка | Мозковий штурм | Музика | Інше",
            "Теми | Рішення | Завдання | Ризики | Відкриті питання | Головні висновки | Поради та рекомендації | Наступні кроки | Підготовка та вказівки | Питання на потім | Подробиці дзвінка | Результати та зобов'язання | Невирішені питання | Передісторія та теми | Головні запитання та відповіді | Важливі цитати | Сигнали та важливі моменти | Додаткові запитання | Основні поняття | Приклади та випадки | Головне | Запитання для навчання | Розділи та частини | Важливі спостереження | Згадані джерела | Розділи | Демонстрації та кроки | Головні думки | Ідеї | Нагадування та завдання | Проблема або мета | Розглянуті ідеї | Яскраві ідеї | Компроміси та побоювання | Наступні експерименти | Музичні ідеї | Тексти та теми | Зведення та аранжування | Наступні записи | Основні моменти | Результати та висновки",
        ],
        "vi": [
            "Tóm tắt | Mô hình | Thời điểm tạo | Thẻ | Định dạng | Không có nội dung nào được ghi lại.",
            "Người phụ trách | Hạn chót | Thời điểm | Các thời điểm | Người nói | Bên | Chủ đề | Loại",
            "Cuộc họp | Cuộc hẹn | Cuộc gọi / Hỗ trợ | Phỏng vấn | Bài giảng / Học tập | Podcast | Video | Ghi chú thoại | Động não | Âm nhạc | Khác",
            "Chủ đề | Quyết định | Việc cần làm | Rủi ro | Câu hỏi còn mở | Phát hiện chính | Lời khuyên và hướng dẫn | Bước tiếp theo | Chuẩn bị và chỉ dẫn | Câu hỏi cần theo dõi | Chi tiết cuộc gọi | Kết quả và cam kết | Vấn đề chưa giải quyết | Bối cảnh và chủ đề | Hỏi đáp chính | Trích dẫn đáng chú ý | Dấu hiệu và điểm nổi bật | Câu hỏi tiếp theo | Khái niệm chính | Ví dụ và trường hợp | Bài học chính | Câu hỏi ôn tập | Chương và phần | Nhận định quan trọng | Tài liệu được nhắc đến | Các phần | Minh họa và các bước | Suy nghĩ chính | Ý tưởng | Lời nhắc và việc cần làm | Vấn đề hoặc mục tiêu | Ý tưởng đã thảo luận | Ý tưởng nổi bật | Được mất và lo ngại | Thử nghiệm tiếp theo | Ý tưởng âm nhạc | Lời bài hát và chủ đề | Phối âm và hòa âm | Lần thu tiếp theo | Điểm chính | Kết quả và kết luận",
        ],
        "yue": [
            "摘要 | 模型 | 產生時間 | 標籤 | 格式 | 未有記錄任何內容。",
            "負責人 | 截止日期 | 時間 | 時間 | 講者 | 相關方 | 主題 | 類型",
            "會議 | 預約 | 電話 / 客服通話 | 訪問 / 面試 | 課堂 / 學習 | Podcast | 影片 | 語音備忘 | 腦震盪 | 音樂 | 其他",
            "主題 | 決定 | 待辦事項 | 風險 | 未解決問題 | 主要發現 | 建議同指引 | 下一步 | 準備同指示 | 需要跟進嘅問題 | 通話詳情 | 結果同承諾 | 未解決事項 | 背景同主題 | 重點問答 | 重要引述 | 訊號同亮點 | 跟進問題 | 核心概念 | 例子同個案 | 重點總結 | 溫習問題 | 章節同段落 | 重要見解 | 提到嘅參考資料 | 部分 | 示範同步驟 | 主要想法 | 想法 | 提醒同待辦事項 | 問題或目標 | 討論過嘅想法 | 突出嘅想法 | 取捨同顧慮 | 下一步試驗 | 音樂構思 | 歌詞同主題 | 混音同編曲 | 下次錄音 | 重點 | 結果同總結",
        ],
        "zh": [
            "摘要 | 模型 | 生成时间 | 标签 | 格式 | 未记录任何内容。",
            "负责人 | 截止日期 | 时间戳 | 时间戳 | 发言人 | 相关方 | 主题 | 类型",
            "会议 | 预约 / 会诊 | 电话 / 客服通话 | 访谈 / 面试 | 课程 / 学习 | 播客 | 视频 | 语音备忘 | 头脑风暴 | 音乐 | 其他",
            "主题 | 决定 | 待办事项 | 风险 | 待解决问题 | 主要发现 | 建议与指导 | 后续步骤 | 准备与注意事项 | 待跟进问题 | 通话详情 | 结果与承诺 | 未解决问题 | 背景与主题 | 核心问答 | 重点引述 | 关键信号与亮点 | 跟进问题 | 核心概念 | 示例与案例 | 关键要点 | 复习思考题 | 章节与片段 | 核心洞见 | 提及的参考资料 | 内容分节 | 演示与步骤 | 核心想法 | 灵感与点子 | 提醒与待办 | 问题与目标 | 探讨的点子 | 突出构想 | 权衡与顾虑 | 下一步实验 | 音乐构思 | 歌词与主题 | 混音与编曲 | 下一轮录制计划 | 要点 | 结论与收获",
        ],
        "zh-Hant": [
            "摘要 | 模型 | 產生時間 | 標籤 | 格式 | 未記錄任何內容。",
            "負責人 | 截止日期 | 時間戳 | 時間戳 | 發言人 | 相關方 | 主題 | 類型",
            "會議 | 預約 / 會診 | 電話 / 客服通話 | 訪談 / 面試 | 課程 / 學習 | 播客 | 影片 | 語音備忘 | 腦力激盪 | 音樂 | 其他",
            "主題 | 決定 | 待辦事項 | 風險 | 待解決問題 | 主要發現 | 建議與指導 | 後續步驟 | 準備與注意事項 | 待跟進問題 | 通話詳情 | 結果與承諾 | 未解決問題 | 背景與主題 | 核心問答 | 重點引述 | 關鍵訊號與亮點 | 跟進問題 | 核心概念 | 範例與案例 | 關鍵要點 | 複習思考題 | 章節與片段 | 核心洞見 | 提及的參考資料 | 內容分節 | 示範與步驟 | 核心想法 | 靈感與點子 | 提醒與待辦 | 問題與目標 | 探討的點子 | 突出構想 | 權衡與顧慮 | 下一步實驗 | 音樂構思 | 歌詞與主題 | 混音與編曲 | 下一輪錄製計畫 | 要點 | 結論與收穫",
        ],
    ]
}
