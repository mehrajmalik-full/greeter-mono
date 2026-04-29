/*
 * This file configures the greeter library module using Java 21.
 */

plugins {
    // Apply the java-library plugin for API and implementation separation
    `java-library`
    `maven-publish`
}

group = "com.example.libs"
version = "1.0.0"

repositories {
    mavenCentral()
}

java {
    toolchain {
        languageVersion.set(JavaLanguageVersion.of(21))
    }
    // Ensure reproducible builds for better caching
    withJavadocJar()
    withSourcesJar()
}

dependencies {
    // Use JUnit Jupiter for testing
    testImplementation("org.junit.jupiter:junit-jupiter-api:5.10.1")
    testRuntimeOnly("org.junit.jupiter:junit-jupiter-engine:5.10.1")
}

tasks.test {
    useJUnitPlatform()
}

publishing {
    repositories {
        maven {
            name = "GitHubPackages"
            url = uri("https://maven.pkg.github.com/mehrajmalik-full/gradle-multi-project-monorepo")
            credentials {
                username = providers.gradleProperty("GITHUB_USERNAME")
                    .orElse(providers.environmentVariable("GITHUB_USERNAME")).orNull
                password = providers.gradleProperty("GITHUB_TOKEN")
                    .orElse(providers.environmentVariable("GITHUB_TOKEN")).orNull
            }
        }
    }
    publications {
        create<MavenPublication>("gpr") {
            groupId = "com.example.libs"
            artifactId = "greeter"
            version = project.version.toString()
            from(components["java"])
        }
    }
}

// Make JAR task reproducible for build cache
tasks.withType<Jar> {
    // Preserve file timestamps for reproducibility
    isPreserveFileTimestamps = false
    isReproducibleFileOrder = true

    // Don't include timestamps in manifest
    manifest {
        attributes(
            "Implementation-Title" to project.name,
            "Implementation-Version" to project.version
        )
    }
}


