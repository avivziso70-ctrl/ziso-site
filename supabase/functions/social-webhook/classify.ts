// Free rule-based classifier for Instagram / Facebook comments (Hebrew + English). No AI, no paid service.
// Order: negative > price > question > compliment > unclear. Per the content thread (round-7/comment-replies.md):
// emoji-only and tagging a friend count as praise; poll answers ("1", "2") and laughter get no auto reply
// (returned as "emoji" = ignored noise).
export type Category = "compliment" | "price" | "question" | "negative" | "unclear" | "emoji";

const POSITIVE_EMOJI = /[❤♥💕💖💗💓💞😍🥰😻🤩🔥👏🙌👌💯✨⭐🌟😊☺💎🏆]/u;
const NEGATIVE_EMOJI = /[👎😡🤬😠💩🤮😤]/u;
const EMOJI = /\p{Extended_Pictographic}|‍|️|⃣|[\u{1F3FB}-\u{1F3FF}]/gu;

const NEGATIVE = [
  "לא מרוצ", "גרוע", "אכזב", "תלונ", "בושה", "רמאי", "נוכל", "לא חוזר", "לא חוזרת",
  "לא ענו", "לא עונים", "לא חזרו", "שירות גרוע", "זבל", "חרא", "מחכה כבר", "מחכים כבר", "עדיין לא הגיע",
  "תקלה", "שבור", "נסדק", "סדוק", "פגום", "פגם", "החזר כספי", "עוקץ", "הונאה", "יקר מדי", "יקר בטירוף",
  "scam", "worst", "terrible", "awful", "disappoint", "refund",
];
const PRICE = [
  "מחיר", "כמה עולה", "כמה זה עולה", "כמה עולים", "כמה זה", "כמה יוצא", "עלות", "עולה?", "₪", "ש\"ח", "ש״ח",
  "למטר", "מ\"ר", "מ״ר", "מטר רבוע", "price", "how much", "cost",
];
const QUESTION_START = [
  "איפה", "מתי", "האם", "יש לכם", "יש לך", "אפשר", "איך", "באיזה", "שעות", "פתוחים", "משלוח", "מגיעים",
  "where", "when", "do you", "can i", "what", "which",
];
const INTEREST = [
  "רוצה כזה", "רוצה כזאת", "רוצים כזה", "מעוניין", "מעוניינת", "מעוניינים", "פרטים", "תחזרו אלי", "תחזרו אליי",
  "דברו איתי", "צרו קשר", "תתקשרו", "interested", "details",
];
const COMPLIMENT = [
  "יפה", "מהמם", "מדהים", "מושלם", "וואו", "ואו", "אהבתי", "מטורף", "חלום", "יפהפה", "שווה", "כל הכבוד",
  "בטירוף", "קסום", "מרהיב", "איזה יופי", "מקסים", "אלופים", "אלופה", "מושקע", "עבודה יפה", "מגניב",
  "beautiful", "love", "amazing", "gorgeous", "stunning", "wow", "nice", "great",
];

const has = (t: string, words: string[]) => words.some((w) => t.includes(w));

export function classify(raw: string): Category {
  const text = (raw || "").toLowerCase().trim();
  const noMentions = text.replace(/@[\p{L}\p{N}_.]+/gu, " ").trim();
  const words = noMentions.replace(EMOJI, " ").replace(/[\s!?.,:;"'׳״\-_()]+/g, " ").trim();
  if (!words) {
    if (NEGATIVE_EMOJI.test(text)) return "negative";
    return "compliment"; // emoji only, or only tagging friends
  }
  if (/^\d{1,2}( או \d{1,2})?$/.test(words)) return "emoji"; // poll answer: answered by hand after 48h
  if (has(noMentions, NEGATIVE) || NEGATIVE_EMOJI.test(text)) return "negative";
  if (has(noMentions, PRICE)) return "price";
  if (has(noMentions, INTEREST)) return "question";
  if (noMentions.includes("?") || QUESTION_START.some((w) => words.startsWith(w.trim()) || noMentions.startsWith(w))) return "question";
  if (has(noMentions, COMPLIMENT) || POSITIVE_EMOJI.test(text)) return "compliment";
  if (/@[\p{L}\p{N}_.]+/u.test(text)) return "compliment"; // tagging a friend ("@dana look") counts as praise
  if (/^((ח|ה)+|lol|haha+)$/.test(words.replace(/\s/g, ""))) return "emoji"; // laughter
  return "unclear";
}
