# CodexReset

Aplikacja na pasku menu pokazuje wykorzystanie limitów Codex i lokalne godziny ich odnowienia. Może wznowić zaznaczone rozmowy przerwane przez limit. Czeka na potwierdzenie dostępności w Codex. Nie zmienia limitów konta.

## Uruchomienie

Potrzebujesz macOS 14 lub nowszego, narzędzi Xcode z obsługą Swift oraz zgodnego, zalogowanego Codex CLI. Obsługiwany jest m.in. plik wykonywalny dostarczany z ChatGPT dla macOS. Własną, zaufaną ścieżkę bezwzględną można wskazać przez CODEX_CLI_PATH. Katalog danych wyznacza CODEX_HOME, domyślnie ~/.codex.

### Podpis w Xcode

1. Otwórz [CodexReset.xcodeproj](CodexReset.xcodeproj) i wybierz schemat **CodexReset** oraz **My Mac**.
2. W nawigatorze projektu wybierz **CodexReset**, następnie w sekcji **Targets** wybierz **CodexReset** i otwórz **Signing & Capabilities**.
3. Dla obu konfiguracji pozostaw zaznaczone **Automatically manage signing** i wybierz swój **Team**. Identyfikator pakietu to `io.github.redzior36.CodexReset`. Zmień go, jeśli jest już zajęty. Zmiana identyfikatora tworzy osobny zestaw preferencji.
4. Użyj **Product → Run** do uruchomienia lokalnego lub **Product → Archive** do przygotowania archiwum. W Organizer wybierz **Distribute App** i sposób dystrybucji odpowiedni dla Twojego konta.

Repozytorium nie zawiera identyfikatora zespołu ani certyfikatów. Hardened Runtime jest włączony. App Sandbox jest wyłączony ze względu na dostęp do lokalnych baz Codex i uruchamianie CLI. Testy uruchomisz przez **Product → Test**. Target testowy działa niezależnie od procesu aplikacji.

### Budowanie przez Swift Package Manager

```sh
swift test
./make_app.sh
```

Ostatni wiersz podaje ścieżkę do lokalnie podpisanego pakietu w dist. Przenieś go do Aplikacji i otwórz. Skrypt nie instaluje usług, nie korzysta z kluczy deweloperskich i nie nadpisuje starszych pakietów. Kompilacja lokalna nie jest notaryzowana przez Apple.

1. Kliknij wskaźnik na pasku menu. Interfejs jest dostępny po angielsku i chińsku.
2. Przy pierwszym uruchomieniu automatyczne wznawianie jest wyłączone. Zaznacz konkretne rozmowy w Overview. Sprawdź treść Command.
3. Włącz Auto-continue, jeśli chcesz wznowić wybrane rozmowy po odzyskaniu limitu. Aplikacja musi pozostać uruchomiona. Nie włączaj równocześnie innego automatu dla tych samych rozmów.
4. Continue Now uruchamia ręczne wysłanie polecenia do wybranych rozmów, również zakończonych. Może to zużyć limit i spowodować wykonanie pracy w projekcie. Sprawdź zaznaczenie przed kliknięciem.
5. W razie niepewnego wyniku sprawdź Log i oryginalną rozmowę. Aplikacja nie powtarza automatycznie takiej próby. Przed zamknięciem poczekaj na koniec pracy w prywatnym procesie Codex, ponieważ zamknięcie może ją przerwać.

Tryb CLI `CodexReset --query` podaje limity i liczbę przerwanych rozmów bez wysyłania poleceń. Opcja `--continue <id>` to rzeczywista próba ręcznego wznowienia.

## Zmiany i weryfikacja

Fork [boyso/codex-reset](https://github.com/boyso/codex-reset) na licencji MIT, z zachowaną historią poprawek [BrenoFariasdaSilva](https://github.com/BrenoFariasdaSilva/codex-reset/tree/5adfb5d). Zakres obejmuje macOS.

- [#7](https://github.com/boyso/codex-reset/issues/7) — okna wynikają z danych planu. Brak okna nie oznacza zerowego zużycia. Dodatkowe blokady i nieaktualne dane wstrzymują wznowienie. Historia odnosi się do okien pięciogodzinnych.
- [#8](https://github.com/boyso/codex-reset/issues/8) — wybór jest zapamiętywany dla katalogu Codex. Wznowienie sprawdza właściciela, ostatnią turę, stan rozmowy i limity. Dziennik prób chroni przed ponownym wysłaniem po restarcie. Brak wymaganych pól w lokalnych bazach lub protokole blokuje wysyłkę.
- [#10](https://github.com/boyso/codex-reset/issues/10) — daty, historia i dziennik reagują na zmianę strefy i ustawień zegara. Tekst błędu nie wyznacza terminu wysyłki.

Poniższe obrazy przedstawiają ten sam natywny panel SwiftUI przed zmianą i po zmianie planu. Dane są syntetyczne. Aby powtórzyć test i zapisać obrazy, ustaw PANEL_EVIDENCE na ścieżkę istniejącego katalogu i uruchom `swift test --filter PanelTests`.

<img src="docs/panel-0.png" width="330" alt="Dwa okna limitów"> <img src="docs/panel-1.png" width="330" alt="Tylko limit tygodniowy">

## Prywatność i granice przeglądu

Przegląd dotyczył źródeł i skryptów projektu. W oryginale występowały szerokie zamykanie procesów, automatyzacja klawiatury, otwieranie baz do zapisu oraz opcjonalny import klucza z szerokim dostępem. Te mechanizmy usunięto. Aplikacja nie edytuje config.toml i nie wymaga uprawnienia Dostępność.

Aplikacja odczytuje metadane rozmów, w tym tytuły, ścieżki i błędy z lokalnych baz SQLite otwieranych tylko do odczytu. Polecenie, zaznaczenia i historia są przechowywane lokalnie w preferencjach, a identyfikatory prób w Application Support/CodexResetRDZ/Recovery. Nie wpisuj sekretów w pole polecenia.

Nie stwierdzono bezpośredniej wysyłki do zewnętrznych usług analitycznych. Komunikacja z CLI odbywa się przez prywatne potoki lub proxy lokalnego gniazda. Sam Codex korzysta z sieci, poświadczeń i uprawnień użytkownika. Przegląd nie obejmuje wewnętrznego kodu CLI ani innych zainstalowanych aplikacji. Protokół i schemat SQLite mogą zmieniać się między wydaniami.

Zweryfikowano kompilację release na Apple Silicon, podpis lokalny, odczyt limitów i testy syntetyczne. Wysyłkę sprawdzono na symulowanym serwerze bez wznawiania prawdziwej rozmowy.
