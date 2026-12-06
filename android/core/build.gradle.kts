plugins {
    kotlin("jvm") version "2.1.0"
    application
}

application { mainClass.set("app.localfiles.core.CliKt") }

repositories { mavenCentral() }

java { sourceCompatibility = JavaVersion.VERSION_17; targetCompatibility = JavaVersion.VERSION_17 }
kotlin { compilerOptions { jvmTarget.set(org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17) } }

dependencies {
    testImplementation(kotlin("test"))
}

tasks.test {
    useJUnitPlatform()
    testLogging { events("passed", "failed", "skipped"); exceptionFormat = org.gradle.api.tasks.testing.logging.TestExceptionFormat.FULL; showStandardStreams = true }
    // Interop tests run against another implementation's server when LF_INTEROP_PORT is set.
    environment("LF_INTEROP_PORT", System.getenv("LF_INTEROP_PORT") ?: "")
    environment("LF_INTEROP_PIN", System.getenv("LF_INTEROP_PIN") ?: "")
}
