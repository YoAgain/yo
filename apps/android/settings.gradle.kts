pluginManagement { repositories { google(); mavenCentral(); gradlePluginPortal() } }
dependencyResolutionManagement { repositoriesMode.set(RepositoriesMode.FAIL_ON_PROJECT_REPOS); repositories { google(); mavenCentral() } }
rootProject.name = "Yo"
include(":app")
// The Wear OS watch as a device of its own (#31, not shipped yet): only with -PyoWear, so the phone's builds (Play,
// F-Droid, the GitHub APK) never configure or build it.
if (providers.gradleProperty("yoWear").isPresent) include(":wear")
