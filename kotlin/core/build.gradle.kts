import org.jetbrains.kotlin.gradle.dsl.JvmTarget

plugins {
    kotlin("jvm")
    kotlin("plugin.serialization")
    `java-library`
    `maven-publish`
}

group = rootProject.group
version = rootProject.version
base.archivesName = "forgekit-core"

// Android API 26 and plain JVM apps read the same classes.
kotlin.compilerOptions {
    jvmTarget = JvmTarget.JVM_17
    freeCompilerArgs.add("-Xjdk-release=17")
    optIn.add("forgekit.ForgeKitInternal")
}

java {
    sourceCompatibility = JavaVersion.VERSION_17
    targetCompatibility = JavaVersion.VERSION_17
    withSourcesJar()
}

dependencies {
    // In the public API: OkHttpClient as a parameter, coroutines and serializers.
    api("com.squareup.okhttp3:okhttp:5.5.0")
    api("org.jetbrains.kotlinx:kotlinx-coroutines-core:1.11.0")
    api("org.jetbrains.kotlinx:kotlinx-serialization-json:1.11.0")
    testImplementation(kotlin("test-junit"))
    testImplementation("com.squareup.okhttp3:mockwebserver:5.5.0")
    testImplementation("org.jetbrains.kotlinx:kotlinx-coroutines-test:1.11.0")
}

tasks.test {
    systemProperty("forgekit.fixtures", rootProject.file("../Fixtures").absolutePath)
}

publishing {
    repositories {
        providers.gradleProperty("releaseDirectory").orNull?.let { maven(uri(it)) { name = "Release" } }
    }
    publications {
        register<MavenPublication>("release") {
            artifactId = "forgekit-core"
            from(components["java"])
        }
    }
}
