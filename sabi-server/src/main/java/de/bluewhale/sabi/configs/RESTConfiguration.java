/*
 * Copyright (c) 2019 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.configs;

import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;
import org.springframework.web.servlet.ViewResolver;

/**
 *
 * Author: Stefan Schubert
 * Date: 27.09.15
 * <p>
 * NOTE the former {@code jsonTemplate} View bean (MappingJackson2JsonView) was removed:
 * no controller returned that view name anymore, and the class silently relied on
 * Jackson 2 (com.fasterxml) being on the classpath — which only happened transitively
 * via the removed auth0/java-jwt dependency.
 */
@Configuration
public class RESTConfiguration
{
    @Bean
    public ViewResolver viewResolver() {
        return new org.springframework.web.servlet.view.BeanNameViewResolver();
    }


}
