/// The form a language gives a number in Settings (CLDR's names and rules, whole numbers; "many" for millions, as in
/// French, is left out). dev/check-settings-l10n.py has the same languages: each file needs exactly the forms named here.
func pluralForm(_ number: Int, _ code: String) -> String {
  let n = abs(number)
  switch code {
  case "ja", "ko": return "other"
  case "fr", "pt-BR": return n <= 1 ? "one" : "other"
  case "ru":
    if (11...14).contains(n % 100) { return "many" }
    return switch n % 10 {
    case 1: "one"
    case 2...4: "few"
    default: "many"
    }
  default: return n == 1 ? "one" : "other"
  }
}
