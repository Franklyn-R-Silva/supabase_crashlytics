group = "dev.devfrs.supabase_crashlytics"
version = "1.0-SNAPSHOT"

buildscript {
    // The newest Kotlin Gradle plugin that still supports what Flutter 3.35 (pubspec's minimum)
    // accepts in an app: Gradle 8.3 and AGP 8.1.1. 2.3 needs AGP 8.2.2 and 2.5 Gradle 8.14;
    // .github/dependabot.yml holds the bumps back.
    val kotlinVersion = "2.2.21"
    repositories {
        google()
        mavenCentral()
    }

    dependencies {
        classpath("com.android.tools.build:gradle:8.12.1")
        classpath("org.jetbrains.kotlin:kotlin-gradle-plugin:$kotlinVersion")
    }
}

allprojects {
    repositories {
        google()
        mavenCentral()
    }
}

plugins {
    id("com.android.library")
}

// pubspec.yaml promises Flutter 3.35, whose apps use AGP 8 and need the Kotlin
// plugin applied here. AGP 9 compiles Kotlin itself unless the app opts out
// with android.builtInKotlin=false, which `flutter create` writes today.
val agpMajor = com.android.Version.ANDROID_GRADLE_PLUGIN_VERSION.substringBefore('.').toInt()
val builtInKotlin =
    agpMajor >= 9 &&
        (providers.gradleProperty("android.builtInKotlin").orNull?.toBoolean() ?: true)

if (!builtInKotlin) {
    apply(plugin = "org.jetbrains.kotlin.android")
}

project.extensions.configure(org.jetbrains.kotlin.gradle.dsl.KotlinAndroidProjectExtension::class.java) {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

android {
    namespace = "dev.devfrs.supabase_crashlytics"

    compileSdk = 36

    // The app's NDK (Flutter pins one per release; its root build script evaluates :app first):
    // any other version is a second ~700 MB download for every app build.
    rootProject.findProject(":app")?.extensions?.findByName("android")
        ?.withGroovyBuilder { getProperty("ndkVersion") as String? }
        ?.let { ndkVersion = it }

    // libsupabase_crashlytics.so: the signal handler in ../src and its JNI glue.
    externalNativeBuild {
        cmake {
            path = file("CMakeLists.txt")
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    sourceSets {
        getByName("main") {
            java.srcDirs("src/main/kotlin")
        }
        getByName("test") {
            java.srcDirs("src/test/kotlin")
        }
    }

    defaultConfig {
        minSdk = 21
        consumerProguardFiles("consumer-rules.pro")
    }

    testOptions {
        unitTests {
            isIncludeAndroidResources = true
            isReturnDefaultValues = true
            all {
                it.outputs.upToDateWhen { false }
                it.testLogging {
                    events("passed", "skipped", "failed", "standardOut", "standardError")
                    showStandardStreams = true
                }
            }
        }
    }
}

dependencies {
    testImplementation("junit:junit:4.13.2")
    // The android.jar of JVM tests has only stubs of org.json.
    testImplementation("org.json:json:20260814")
}
