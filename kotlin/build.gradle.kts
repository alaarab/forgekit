plugins {
    id("com.android.library") version "9.4.1"
    kotlin("plugin.serialization") version "2.4.20"
    `maven-publish`
}

group = "dev.gitboy"
version = "0.1.0"

android {
    namespace = "forgekit"
    compileSdk = 36

    defaultConfig {
        minSdk = 26
    }

    publishing {
        singleVariant("release") {
            withSourcesJar()
        }
    }

    testOptions.unitTests.all {
        it.systemProperty("forgekit.fixtures", rootProject.file("../Fixtures").absolutePath)
    }
}

dependencies {
    implementation("com.squareup.okhttp3:okhttp:5.5.0")
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-core:1.11.0")
    implementation("org.jetbrains.kotlinx:kotlinx-serialization-json:1.11.0")
    testImplementation(kotlin("test-junit", "2.4.20"))
}

publishing {
    publications {
        register<MavenPublication>("release") {
            afterEvaluate { from(components["release"]) }
        }
    }
}
