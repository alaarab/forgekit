buildscript {
    // Gradle pins its Kotlin DSL classpath to the embedded annotations JAR.
    // AGP also brings a newer annotations JAR through ddmlib and layoutlib.
    configurations.classpath {
        resolutionStrategy.force("org.jetbrains:annotations:13.0")
    }
}

plugins {
    id("com.android.library") version "9.4.1"
    kotlin("jvm") version "2.4.20" apply false
    kotlin("plugin.serialization") version "2.4.20"
    `maven-publish`
}

group = "dev.gitboy"
version = "0.5.0"

android {
    namespace = "forgekit"
    compileSdk = 37
    buildToolsVersion = "36.0.0"

    defaultConfig {
        minSdk = 26
    }

    publishing {
        singleVariant("release") {
            withSourcesJar()
        }
    }

}

dependencies {
    api(project(":core"))
    testImplementation(kotlin("test-junit", "2.4.20"))
}

publishing {
    repositories {
        providers.gradleProperty("releaseDirectory").orNull?.let { maven(uri(it)) { name = "Release" } }
    }
    publications {
        register<MavenPublication>("release") {
            afterEvaluate { from(components["release"]) }
        }
    }
}
