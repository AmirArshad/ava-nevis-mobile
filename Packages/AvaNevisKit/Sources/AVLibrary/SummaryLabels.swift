import Foundation

/// The fixed words of a shared summary, in the language of the summary.
///
/// Taken word for word from the desktop app (`backend/summaries/language_label_data.py` at `3aa60045`),
/// so that both apps call the same thing the same. A change there has to be made here too.
struct SummaryLabels {
    let title, model, generated, owner, due, timestamp, timestamps: String
    private let sections: [String: String]

    /// `language` is a code such as "de". Without words of its own a language gets the English ones.
    init(language: String, prose: String) {
        var key = TranscriptMarkdown.primaryLanguage(language) ?? "en"
        // Two languages are written in two scripts: the text decides, as on the desktop.
        if key == "zh", prose.contains(where: Self.traditional.contains) { key = "zh-Hant" }
        if key == "pa", prose.unicodeScalars.contains(where: { (0x600 ... 0x6FF).contains($0.value) }) { key = "pa-Arab" }
        let words = (Self.table[key] ?? Self.table["en"] ?? "").components(separatedBy: " | ")
        func word(_ index: Int) -> String { words.indices.contains(index) ? words[index] : "" }
        title = word(0); model = word(1); generated = word(2)
        owner = word(3); due = word(4); timestamp = word(5); timestamps = word(6)
        sections = ["key_points": word(7), "outcomes_and_takeaways": word(8), "next_steps": word(9), "open_questions": word(10)]
    }

    /// Another part of the desktop's has no word here: `action_items` is "Action items".
    func section(_ key: String) -> String {
        if let words = sections[key] { return words }
        let words = key.replacingOccurrences(of: "_", with: " ")
        return words.prefix(1).uppercased() + words.dropFirst()
    }

    private static let traditional = Set("會議們週準備預還設備問題負責試驗擴學習課講重點總結內容資訊觀眾聲樂錄音聽說話記錄這個為與從後發現關於經過進行應該時間開創藝術製作實踐設計")

    /// title | model | generated | owner | due | timestamp | timestamps | the four parts in their order
    static let table: [String: String] = [
        "ar": "ملخص | النموذج | تاريخ الإنشاء | المسؤول | الموعد النهائي | الوقت | الأوقات | النقاط الرئيسية | النتائج والخلاصات | الخطوات التالية | أسئلة مفتوحة",
        "bg": "Резюме | Модел | Създадено | Отговорник | Срок | Час | Часове | Основни точки | Резултати и изводи | Следващи стъпки | Отворени въпроси",
        "cs": "Shrnutí | Model | Vytvořeno | Odpovědná osoba | Termín | Čas | Časy | Hlavní body | Výsledky a závěry | Další kroky | Otevřené otázky",
        "da": "Resumé | Model | Oprettet | Ansvarlig | Frist | Tidspunkt | Tidspunkter | Hovedpunkter | Resultater og konklusioner | Næste skridt | Åbne spørgsmål",
        "de": "Zusammenfassung | Modell | Erstellt | Verantwortlich | Fällig | Zeitstempel | Zeitstempel | Kernpunkte | Ergebnisse und Fazit | Nächste Schritte | Offene Fragen",
        "el": "Περίληψη | Μοντέλο | Δημιουργήθηκε | Υπεύθυνος | Προθεσμία | Ώρα | Ώρες | Κύρια σημεία | Αποτελέσματα και συμπεράσματα | Επόμενα βήματα | Ανοιχτές ερωτήσεις",
        "en": "Summary | Model | Generated | Owner | Due | Timestamp | Timestamps | Key Points | Outcomes & Takeaways | Next Steps | Open Questions",
        "es": "Resumen | Modelo | Generado | Responsable | Fecha límite | Marca de tiempo | Marcas de tiempo | Puntos clave | Resultados y conclusiones | Próximos pasos | Preguntas abiertas",
        "et": "Kokkuvõte | Mudel | Loodud | Vastutaja | Tähtaeg | Aeg | Ajad | Põhipunktid | Tulemused ja järeldused | Järgmised sammud | Lahtised küsimused",
        "fa": "خلاصه | مدل | تاریخ ایجاد | مسئول | مهلت | زمان | زمان‌ها | نکات اصلی | نتایج و جمع‌بندی | گام‌های بعدی | پرسش‌های باز",
        "fi": "Yhteenveto | Malli | Luotu | Vastuuhenkilö | Määräaika | Aika | Ajat | Pääkohdat | Tulokset ja johtopäätökset | Seuraavat vaiheet | Avoimet kysymykset",
        "fil": "Buod | Modelo | Ginawa noong | Responsable | Takdang petsa | Oras | Mga oras | Mga pangunahing punto | Mga resulta at aral | Mga susunod na hakbang | Mga tanong na wala pang sagot",
        "fr": "Résumé | Modèle | Généré | Responsable | Échéance | Horodatage | Horodatages | Points clés | Résultats et enseignements | Prochaines étapes | Questions ouvertes",
        "hi": "सारांश | मॉडल | तैयार किया गया | जिम्मेदार | समय सीमा | समय | समय | मुख्य बिंदु | परिणाम और निष्कर्ष | अगले कदम | खुले प्रश्न",
        "hr": "Sažetak | Model | Izrađeno | Odgovorna osoba | Rok | Vrijeme | Vremena | Glavne točke | Rezultati i zaključci | Sljedeći koraci | Otvorena pitanja",
        "hu": "Összefoglaló | Modell | Létrehozva | Felelős | Határidő | Időpont | Időpontok | Fő pontok | Eredmények és tanulságok | Következő lépések | Nyitott kérdések",
        "id": "Ringkasan | Model | Dibuat | Penanggung jawab | Tenggat | Waktu | Waktu | Poin utama | Hasil dan kesimpulan | Langkah berikutnya | Pertanyaan terbuka",
        "it": "Riepilogo | Modello | Generato | Responsabile | Scadenza | Orario | Orari | Punti principali | Esiti e conclusioni | Prossimi passi | Domande aperte",
        "ja": "要約 | モデル | 生成日時 | 担当者 | 期限 | 時刻 | 時刻 | 要点 | 結果とまとめ | 次のステップ | 未解決の質問",
        "ko": "요약 | 모델 | 생성 시각 | 담당자 | 기한 | 시각 | 시각 | 핵심 포인트 | 결과 및 요점 | 다음 단계 | 미해결 질문",
        "lt": "Santrauka | Modelis | Sukurta | Atsakingas asmuo | Terminas | Laikas | Laikai | Pagrindiniai punktai | Rezultatai ir išvados | Kiti žingsniai | Atviri klausimai",
        "lv": "Kopsavilkums | Modelis | Izveidots | Atbildīgais | Termiņš | Laiks | Laiki | Galvenie punkti | Rezultāti un secinājumi | Nākamie soļi | Atklātie jautājumi",
        "mk": "Резиме | Модел | Создадено | Одговорно лице | Рок | Време | Времиња | Главни точки | Резултати и заклучоци | Следни чекори | Отворени прашања",
        "ms": "Ringkasan | Model | Dibuat | Penanggungjawab | Tarikh akhir | Masa | Masa | Perkara utama | Hasil dan kesimpulan | Langkah seterusnya | Soalan terbuka",
        "mt": "Sommarju | Mudell | Maħluq | Responsabbli | Skadenza | Ħin | Ħinijiet | Punti ewlenin | Riżultati u konklużjonijiet | Passi li jmiss | Mistoqsijiet miftuħa",
        "nl": "Samenvatting | Model | Gemaakt | Verantwoordelijke | Deadline | Tijdstip | Tijdstippen | Hoofdpunten | Resultaten en conclusies | Volgende stappen | Open vragen",
        "pa": "ਸਾਰ | ਮਾਡਲ | ਤਿਆਰ ਕੀਤਾ | ਜ਼ਿੰਮੇਵਾਰ | ਮਿਆਦ | ਸਮਾਂ | ਸਮੇਂ | ਮੁੱਖ ਨੁਕਤੇ | ਨਤੀਜੇ ਅਤੇ ਸਿੱਟੇ | ਅਗਲੇ ਕਦਮ | ਖੁੱਲ੍ਹੇ ਸਵਾਲ",
        "pa-Arab": "خلاصہ | ماڈل | تیار کیتا | ذمہ وار | آخری تاریخ | ویلا | ویلے | اہم نکات | نتائج تے خلاصہ | اگلے قدم | کھلے سوال",
        "pl": "Podsumowanie | Model | Utworzono | Osoba odpowiedzialna | Termin | Czas | Czasy | Główne punkty | Wyniki i wnioski | Następne kroki | Otwarte pytania",
        "pt": "Resumo | Modelo | Gerado | Responsável | Prazo | Horário | Horários | Pontos principais | Resultados e conclusões | Próximos passos | Questões em aberto",
        "ro": "Rezumat | Model | Creat | Responsabil | Termen | Moment | Momente | Puncte principale | Rezultate și concluzii | Pașii următori | Întrebări deschise",
        "ru": "Краткое содержание | Модель | Создано | Ответственный | Срок | Время | Время | Основные моменты | Результаты и выводы | Следующие шаги | Открытые вопросы",
        "sk": "Zhrnutie | Model | Vytvorené | Zodpovedná osoba | Termín | Čas | Časy | Hlavné body | Výsledky a závery | Ďalšie kroky | Otvorené otázky",
        "sl": "Povzetek | Model | Ustvarjeno | Odgovorna oseba | Rok | Čas | Časi | Glavne točke | Rezultati in sklepi | Naslednji koraki | Odprta vprašanja",
        "sv": "Sammanfattning | Modell | Skapad | Ansvarig | Förfaller | Tidpunkt | Tidpunkter | Huvudpunkter | Resultat och slutsatser | Nästa steg | Öppna frågor",
        "th": "สรุป | โมเดล | สร้างเมื่อ | ผู้รับผิดชอบ | กำหนดเสร็จ | เวลา | เวลา | ประเด็นหลัก | ผลลัพธ์และข้อสรุป | ขั้นตอนต่อไป | คำถามที่ยังไม่มีคำตอบ",
        "tr": "Özet | Model | Oluşturuldu | Sorumlu | Son tarih | Zaman | Zamanlar | Ana noktalar | Sonuçlar ve çıkarımlar | Sonraki adımlar | Açık sorular",
        "uk": "Підсумок | Модель | Створено | Відповідальна особа | Термін | Час | Час | Основні моменти | Результати та висновки | Наступні кроки | Відкриті питання",
        "vi": "Tóm tắt | Mô hình | Thời điểm tạo | Người phụ trách | Hạn chót | Thời điểm | Các thời điểm | Điểm chính | Kết quả và kết luận | Bước tiếp theo | Câu hỏi còn mở",
        "yue": "摘要 | 模型 | 產生時間 | 負責人 | 截止日期 | 時間 | 時間 | 重點 | 結果同總結 | 下一步 | 未解決問題",
        "zh": "摘要 | 模型 | 生成时间 | 负责人 | 截止日期 | 时间戳 | 时间戳 | 要点 | 结论与收获 | 后续步骤 | 待解决问题",
        "zh-Hant": "摘要 | 模型 | 產生時間 | 負責人 | 截止日期 | 時間戳 | 時間戳 | 要點 | 結論與收穫 | 後續步驟 | 待解決問題",
    ]
}
