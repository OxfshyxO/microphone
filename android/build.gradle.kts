allprojects {
    repositories {
        google()
        mavenCentral()
        maven { url = uri("https://jitpack.io") }
    }
}

val newBuildDir: Directory = rootProject.layout.buildDirectory.dir("../../build").get()
rootProject.layout.buildDirectory.value(newBuildDir)

subprojects {
    val newSubprojectBuildDir: Directory = newBuildDir.dir(project.name)
    project.layout.buildDirectory.value(newSubprojectBuildDir)

    // Force Java 17 for Android modules via compileOptions
    plugins.withId("com.android.application") {
        val ext = extensions.findByType(com.android.build.api.dsl.ApplicationExtension::class.java)
        ext?.compileOptions {
            sourceCompatibility = JavaVersion.VERSION_17
            targetCompatibility = JavaVersion.VERSION_17
        }
    }
    plugins.withId("com.android.library") {
        val ext = extensions.findByType(com.android.build.api.dsl.LibraryExtension::class.java)
        ext?.compileOptions {
            sourceCompatibility = JavaVersion.VERSION_17
            targetCompatibility = JavaVersion.VERSION_17
        }
    }

    // Align Java compile target to 17 for all subprojects (fallback)
    tasks.withType<JavaCompile>().configureEach {
        sourceCompatibility = JavaVersion.VERSION_17.toString()
        targetCompatibility = JavaVersion.VERSION_17.toString()
    }

    // Align Kotlin JVM target/toolchain to 17 for all Kotlin Android modules
    fun configureKotlin() {
        tasks.withType<org.jetbrains.kotlin.gradle.tasks.KotlinCompile>().configureEach {
            kotlinOptions {
                jvmTarget = "17"
            }
        }
        // Also set jvm toolchain when available
        extensions.findByName("kotlin")?.let { ext ->
            try {
                @Suppress("UNCHECKED_CAST")
                val kExt = ext as org.jetbrains.kotlin.gradle.dsl.KotlinProjectExtension
                kExt.jvmToolchain(17)
            } catch (_: Throwable) {
                // ignore if not supported
            }
        }
    }
    plugins.withId("org.jetbrains.kotlin.android") { configureKotlin() }
    plugins.withId("kotlin-android") { configureKotlin() }

    // Ensure overrides win over plugin defaults
    afterEvaluate {
        tasks.withType<JavaCompile>().configureEach {
            sourceCompatibility = JavaVersion.VERSION_17.toString()
            targetCompatibility = JavaVersion.VERSION_17.toString()
            // options.release.set(17) // optional
        }
        tasks.withType<org.jetbrains.kotlin.gradle.tasks.KotlinCompile>().configureEach {
            kotlinOptions {
                jvmTarget = "17"
            }
        }
    }
}

tasks.register<Delete>("clean") {
    delete(rootProject.layout.buildDirectory)
}
