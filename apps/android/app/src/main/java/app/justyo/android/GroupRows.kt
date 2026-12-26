package app.justyo.android

import uniffi.yo.LeftOut
import uniffi.yo.NotAdded

/** The most members of a group until the hub answers, and where it names none (Oy spec 3.4). */
const val GROUP_SIZE = 20

/** How many of [chosen] others are too many for a group of [size] with this account in it. */
internal fun groupOver(chosen: Int, size: Int) = (chosen + 1 - size).coerceAtLeast(0)

/** Whether a sheet says how many a group takes: only once [count] is near [size]. */
internal fun nearGroupSize(count: Int, size: Int) = count + 5 >= size

/** Someone in a group's sheet. */
internal data class Person(val user: String, val name: String)

/** A group's members but this account, and the friends to add: by name, those the search finds. */
internal data class GroupRows(val members: List<Person>, val others: List<Person>)

private val ByName = compareBy(String.CASE_INSENSITIVE_ORDER, Person::name)

private fun Person.found(search: String) = search.isEmpty() || name.contains(search, ignoreCase = true)

/** The rows of a group's sheet, each name looked up once. For a thread that may take its time (1,000 friends). */
internal fun groupRows(friends: List<Friend>, members: List<String>, me: String?, search: String, unknown: String): GroupRows {
    val names = HashMap<String, String>()
    friends.forEach { if (it.group == null && it.user != null) names.putIfAbsent(it.user, it.name) }
    val inside = members.toHashSet()
    val wanted = search.trim()
    return GroupRows(
        members = inside.filter { it != me }.map { Person(it, names[it] ?: unknown) }.filter { it.found(wanted) }.sortedWith(ByName),
        others = groupChoices(friends, wanted).filter { it.user != me && it.user !in inside }.sortedWith(ByName),
    )
}

/** The friends a group can be made with, in the list's order: those the search finds. */
internal fun groupChoices(friends: List<Friend>, search: String): List<Person> {
    val wanted = search.trim()
    return friends.filter { it.group == null && !it.blocked && !it.gone }
        .mapNotNull { friend -> friend.user?.let { Person(it, friend.name) } }
        .filter { it.found(wanted) }.distinctBy { it.user }
}

/** Who could not be added, by reason: "MIA, LEO, ZOE +4" each. */
internal fun leftOutNames(leftOut: List<LeftOut>, name: (String) -> String): List<Pair<NotAdded, String>> =
    NotAdded.entries.mapNotNull { why ->
        val names = leftOut.filter { it.why == why }.map { name(it.user) }
        if (names.isEmpty()) null
        else why to names.take(3).joinToString(", ") + if (names.size > 3) " +${names.size - 3}" else ""
    }
